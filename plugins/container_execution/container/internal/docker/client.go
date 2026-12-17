// Package docker is the small slice of the Docker Engine API the broker
// uses, hand-written so the one process holding the daemon stays readable.
package docker

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
)

// APIError is a non-2xx answer from the daemon.
type APIError struct {
	Status  int
	Message string
}

func (e *APIError) Error() string { return fmt.Sprintf("docker: %d %s", e.Status, e.Message) }

// IsNotFound reports a 404.
func IsNotFound(err error) bool {
	var api *APIError
	return errors.As(err, &api) && api.Status == http.StatusNotFound
}

// Client talks to one daemon.
type Client struct {
	http    *http.Client
	dial    func(ctx context.Context) (net.Conn, error)
	auth    func(image string) string
	version string
}

// New returns a client for address: a unix socket path, unix:///path, or
// tcp://host:port. auth returns the X-Registry-Auth header for an image.
func New(address string, auth func(image string) string) *Client {
	network, target := "unix", address
	switch {
	case strings.HasPrefix(address, "unix://"):
		target = strings.TrimPrefix(address, "unix://")
	case strings.HasPrefix(address, "tcp://"):
		network, target = "tcp", strings.TrimPrefix(address, "tcp://")
	}
	dial := func(ctx context.Context) (net.Conn, error) {
		var dialer net.Dialer
		return dialer.DialContext(ctx, network, target)
	}
	transport := &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) { return dial(ctx) }}
	if auth == nil {
		auth = func(string) string { return "" }
	}
	return &Client{http: &http.Client{Transport: transport}, dial: dial, auth: auth, version: "/v1.44"}
}

func (c *Client) send(ctx context.Context, method, path string, query url.Values, body any, header http.Header) (*http.Response, error) {
	var reader io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return nil, err
		}
		reader = bytes.NewReader(raw)
	}
	target := "http://docker" + c.version + path
	if len(query) > 0 {
		target += "?" + query.Encode()
	}
	req, err := http.NewRequestWithContext(ctx, method, target, reader)
	if err != nil {
		return nil, err
	}
	for key, values := range header {
		req.Header[key] = values
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode >= 200 && resp.StatusCode < 300 || resp.StatusCode == http.StatusNotModified {
		return resp, nil
	}
	defer resp.Body.Close()
	var payload struct {
		Message string `json:"message"`
	}
	_ = json.NewDecoder(io.LimitReader(resp.Body, 64<<10)).Decode(&payload)
	return nil, &APIError{Status: resp.StatusCode, Message: payload.Message}
}

func (c *Client) do(ctx context.Context, method, path string, query url.Values, body, out any) error {
	resp, err := c.send(ctx, method, path, query, body, nil)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if out == nil {
		_, _ = io.Copy(io.Discard, resp.Body)
		return nil
	}
	return json.NewDecoder(resp.Body).Decode(out)
}

// Ping checks the daemon answers.
func (c *Client) Ping(ctx context.Context) error {
	return c.do(ctx, http.MethodGet, "/_ping", nil, nil, nil)
}

// ImageExists reports whether ref is present locally.
func (c *Client) ImageExists(ctx context.Context, ref string) (bool, error) {
	err := c.do(ctx, http.MethodGet, "/images/"+ref+"/json", nil, nil, nil)
	if IsNotFound(err) {
		return false, nil
	}
	return err == nil, err
}

// PullImage pulls ref. An error mid-pull arrives inside a 200 stream.
func (c *Client) PullImage(ctx context.Context, ref string) error {
	header := http.Header{}
	if auth := c.auth(ref); auth != "" {
		header.Set("X-Registry-Auth", auth)
	}
	resp, err := c.send(ctx, http.MethodPost, "/images/create", url.Values{"fromImage": {ref}}, nil, header)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	decoder := json.NewDecoder(resp.Body)
	for {
		var event struct {
			Error string `json:"error"`
		}
		if err := decoder.Decode(&event); err == io.EOF {
			return nil
		} else if err != nil {
			return err
		}
		if event.Error != "" {
			return errors.New(event.Error)
		}
	}
}

// CreateContainer creates a container named name.
func (c *Client) CreateContainer(ctx context.Context, name string, req CreateRequest) (string, error) {
	var out struct {
		ID string `json:"Id"`
	}
	err := c.do(ctx, http.MethodPost, "/containers/create", url.Values{"name": {name}}, req, &out)
	return out.ID, err
}

// StartContainer starts a created container.
func (c *Client) StartContainer(ctx context.Context, id string) error {
	return c.do(ctx, http.MethodPost, "/containers/"+id+"/start", nil, nil, nil)
}

// KillContainer sends signal to the container's init process.
func (c *Client) KillContainer(ctx context.Context, id, signal string) error {
	return c.do(ctx, http.MethodPost, "/containers/"+id+"/kill", url.Values{"signal": {signal}}, nil, nil)
}

// RemoveContainer force-removes a container.
func (c *Client) RemoveContainer(ctx context.Context, id string) error {
	err := c.do(ctx, http.MethodDelete, "/containers/"+id, url.Values{"force": {"1"}}, nil, nil)
	if IsNotFound(err) {
		return nil
	}
	return err
}

// WaitContainer blocks until the container is not running and returns its
// exit code.
func (c *Client) WaitContainer(ctx context.Context, id string) (int, error) {
	var out struct {
		StatusCode int `json:"StatusCode"`
		Error      *struct {
			Message string `json:"Message"`
		} `json:"Error"`
	}
	if err := c.do(ctx, http.MethodPost, "/containers/"+id+"/wait", url.Values{"condition": {"not-running"}}, nil, &out); err != nil {
		return 0, err
	}
	if out.Error != nil && out.Error.Message != "" {
		return 0, errors.New(out.Error.Message)
	}
	return out.StatusCode, nil
}

// ListContainers returns the ids of every container carrying label.
func (c *Client) ListContainers(ctx context.Context, label string) ([]string, error) {
	raw, _ := json.Marshal(map[string][]string{"label": {label}})
	var out []struct {
		ID string `json:"Id"`
	}
	if err := c.do(ctx, http.MethodGet, "/containers/json", url.Values{"all": {"1"}, "filters": {string(raw)}}, nil, &out); err != nil {
		return nil, err
	}
	ids := make([]string, 0, len(out))
	for _, container := range out {
		ids = append(ids, container.ID)
	}
	return ids, nil
}

// SelfMounts returns the Destination -> Source of the container named id,
// so a broker running under Docker can learn where its volumes live on the
// daemon's side.
func (c *Client) SelfMounts(ctx context.Context, id string) (map[string]string, error) {
	var out struct {
		Mounts []struct {
			Source      string `json:"Source"`
			Destination string `json:"Destination"`
		} `json:"Mounts"`
	}
	if err := c.do(ctx, http.MethodGet, "/containers/"+id+"/json", nil, nil, &out); err != nil {
		return nil, err
	}
	mounts := map[string]string{}
	for _, mount := range out.Mounts {
		mounts[mount.Destination] = mount.Source
	}
	return mounts, nil
}

// FollowLogs streams the container's stdout and stderr until it exits,
// calling emit for each chunk with 1 (stdout) or 2 (stderr).
func (c *Client) FollowLogs(ctx context.Context, id string, emit func(stream byte, payload []byte) error) error {
	query := url.Values{"follow": {"1"}, "stdout": {"1"}, "stderr": {"1"}}
	resp, err := c.send(ctx, http.MethodGet, "/containers/"+id+"/logs", query, nil, nil)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	return Demux(resp.Body, emit)
}

// Demux reads Docker's multiplexed stream: an 8-byte header (stream, three
// zero bytes, big-endian length) per payload.
func Demux(r io.Reader, emit func(stream byte, payload []byte) error) error {
	reader := bufio.NewReader(r)
	var header [8]byte
	for {
		if _, err := io.ReadFull(reader, header[:]); err == io.EOF {
			return nil
		} else if err != nil {
			return err
		}
		size := binary.BigEndian.Uint32(header[4:])
		payload := make([]byte, size)
		if _, err := io.ReadFull(reader, payload); err != nil {
			return err
		}
		stream := header[0]
		if stream != 2 {
			stream = 1
		}
		if err := emit(stream, payload); err != nil {
			return err
		}
	}
}

// WriteStdin attaches to a created container's stdin, writes data, and
// closes it. The container must have been created with OpenStdin and
// StdinOnce, so closing the attach closes the command's stdin.
func (c *Client) WriteStdin(ctx context.Context, id string, data []byte) error {
	conn, err := c.dial(ctx)
	if err != nil {
		return err
	}
	defer conn.Close()
	request := fmt.Sprintf("POST %s/containers/%s/attach?stream=1&stdin=1 HTTP/1.1\r\nHost: docker\r\nConnection: Upgrade\r\nUpgrade: tcp\r\nContent-Length: 0\r\n\r\n", c.version, id)
	if _, err := io.WriteString(conn, request); err != nil {
		return err
	}
	reader := bufio.NewReader(conn)
	resp, err := http.ReadResponse(reader, nil)
	if err != nil {
		return err
	}
	if resp.StatusCode != http.StatusSwitchingProtocols && resp.StatusCode != http.StatusOK {
		return &APIError{Status: resp.StatusCode, Message: "attach refused"}
	}
	if _, err := conn.Write(data); err != nil {
		return err
	}
	if closer, ok := conn.(interface{ CloseWrite() error }); ok {
		return closer.CloseWrite()
	}
	return nil
}

// RegistryAuth builds X-Registry-Auth headers from a Docker config.json, for
// the registries it has credentials for.
func RegistryAuth(config []byte) (func(image string) string, error) {
	var parsed struct {
		Auths map[string]struct {
			Auth string `json:"auth"`
		} `json:"auths"`
	}
	if err := json.Unmarshal(config, &parsed); err != nil {
		return nil, err
	}
	headers := map[string]string{}
	for registry, entry := range parsed.Auths {
		decoded, err := base64.StdEncoding.DecodeString(entry.Auth)
		if err != nil {
			continue
		}
		user, password, ok := strings.Cut(string(decoded), ":")
		if !ok {
			continue
		}
		host := strings.TrimPrefix(strings.TrimPrefix(registry, "https://"), "http://")
		host, _, _ = strings.Cut(host, "/")
		raw, _ := json.Marshal(map[string]string{"username": user, "password": password, "serveraddress": host})
		headers[host] = base64.URLEncoding.EncodeToString(raw)
	}
	return func(image string) string {
		host, _, _ := strings.Cut(image, "/")
		return headers[host]
	}, nil
}
