/* Syrus preview capability bootstrap. Injected before any preview code in
 * interactive sessions only. It is a convenience layer: it turns the page's
 * attempts to reach the network, open links, submit forms, download, use the
 * clipboard or ask for a device into requests to the trusted Syrus chrome that
 * embeds this frame. It holds no authority. Everything it asks for is decided
 * (and enforced) outside the page: the CSP, the iframe sandbox and the
 * Permissions-Policy deny everything by default, and fetches are performed by
 * the Syrus server only after chrome grants them. If a page removes or
 * bypasses these shims, it simply loses the ability to ask. */
(function () {
  "use strict"
  if (window.__syrusPreviewBootstrap) return
  Object.defineProperty(window, "__syrusPreviewBootstrap", { value: true })

  var host = window.parent
  if (!host || host === window) return
  var nativeFetch = window.fetch ? window.fetch.bind(window) : null
  var pending = Object.create(null)
  var counter = 0
  var blobs = new Map()
  var reportedOrigins = Object.create(null)
  var TARGET = "*" // the sandboxed frame has an opaque origin; chrome checks event.source

  window.addEventListener("message", function (event) {
    if (event.source !== host) return
    var message = event.data
    if (!message || message.source !== "syrus-preview-host" || typeof message.id !== "string") return
    var entry = pending[message.id]
    if (!entry) return
    delete pending[message.id]
    if (message.ok) entry.resolve(message.result)
    else entry.reject(Object.assign(new Error(message.error || "denied"), { code: message.error || "denied" }))
  })

  function request(capability, params, transfer) {
    return new Promise(function (resolve, reject) {
      var id = "r" + ++counter + "-" + Math.random().toString(36).slice(2)
      pending[id] = { resolve: resolve, reject: reject }
      host.postMessage({ source: "syrus-preview", v: 1, type: "request", id: id, capability: capability, params: params || {} }, TARGET, transfer || [])
    })
  }

  function notice(type, data) {
    host.postMessage({ source: "syrus-preview", v: 1, type: type, params: data }, TARGET)
  }

  function absolute(url) {
    try { return new URL(String(url), document.baseURI) } catch (_e) { return null }
  }

  function external(url) {
    return !!url && (url.protocol === "http:" || url.protocol === "https:") && url.origin !== location.origin
  }

  function toBase64(buffer) {
    var bytes = new Uint8Array(buffer)
    var out = ""
    for (var i = 0; i < bytes.length; i += 0x8000) out += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000))
    return btoa(out)
  }

  function fromBase64(value) {
    var raw = atob(value || "")
    var bytes = new Uint8Array(raw.length)
    for (var i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i)
    return bytes
  }

  function brokered(url, method, headers, body, capability) {
    return request(capability || "network", { url: url, method: method, headers: headers, body: body ? toBase64(body) : null })
  }

  // fetch ---------------------------------------------------------------
  window.fetch = function (input, init) {
    var req
    try { req = new Request(input, init) } catch (e) { return Promise.reject(e) }
    var url = absolute(req.url)
    if (!external(url)) return nativeFetch ? nativeFetch(input, init) : Promise.reject(new TypeError("Failed to fetch"))
    var headers = {}
    req.headers.forEach(function (value, name) { headers[name] = value })
    return req.arrayBuffer().then(function (buffer) {
      var hasBody = buffer.byteLength > 0 && req.method !== "GET" && req.method !== "HEAD"
      return brokered(url.href, req.method, headers, hasBody ? buffer : null)
    }).then(function (result) {
      var nullBody = result.status === 204 || result.status === 205 || result.status === 304 || req.method === "HEAD"
      return new Response(nullBody ? null : fromBase64(result.body), { status: result.status, headers: result.headers })
    }, function (error) {
      throw new TypeError("Failed to fetch: " + (error && error.code ? error.code : "denied"))
    })
  }

  // XMLHttpRequest ----------------------------------------------------------
  var NativeXHR = window.XMLHttpRequest
  function BrokeredXHR() {
    this._native = new NativeXHR()
    this._listeners = {}
    this._headers = {}
    this.readyState = 0
    this.status = 0
    this.responseType = ""
    this.response = null
    this.responseText = ""
    this.timeout = 0
    this.withCredentials = false
  }
  BrokeredXHR.prototype.open = function (method, url) {
    this._method = String(method).toUpperCase()
    this._url = absolute(url)
    if (!external(this._url)) { this._passthrough = true; return this._native.open.apply(this._native, arguments) }
    this._setState(1)
  }
  BrokeredXHR.prototype.setRequestHeader = function (name, value) {
    if (this._passthrough) return this._native.setRequestHeader(name, value)
    this._headers[name] = value
  }
  BrokeredXHR.prototype.send = function (body) {
    var self = this
    if (this._passthrough) return this._native.send(body)
    var bytes = null
    if (typeof body === "string") bytes = new TextEncoder().encode(body).buffer
    else if (body instanceof ArrayBuffer) bytes = body
    else if (body && body.buffer instanceof ArrayBuffer) bytes = body.buffer
    brokered(this._url.href, this._method, this._headers, bytes).then(function (result) {
      var data = fromBase64(result.body)
      self._responseHeaders = result.headers
      self.status = result.status
      self.statusText = ""
      self.responseURL = self._url.href
      var text = new TextDecoder().decode(data)
      if (self.responseType === "arraybuffer") self.response = data.buffer
      else if (self.responseType === "json") { try { self.response = JSON.parse(text) } catch (_e) { self.response = null } }
      else if (self.responseType === "blob") self.response = new Blob([data])
      else { self.response = text; self.responseText = text }
      self._setState(4)
      self._fire("load")
      self._fire("loadend")
    }, function () {
      self._setState(4)
      self._fire("error")
      self._fire("loadend")
    })
  }
  BrokeredXHR.prototype.abort = function () { if (this._passthrough) this._native.abort() }
  BrokeredXHR.prototype.getResponseHeader = function (name) {
    if (this._passthrough) return this._native.getResponseHeader(name)
    var value = (this._responseHeaders || {})[String(name).toLowerCase()]
    return value === undefined ? null : value
  }
  BrokeredXHR.prototype.getAllResponseHeaders = function () {
    if (this._passthrough) return this._native.getAllResponseHeaders()
    var headers = this._responseHeaders || {}
    return Object.keys(headers).map(function (name) { return name + ": " + headers[name] }).join("\r\n")
  }
  BrokeredXHR.prototype.overrideMimeType = function (type) { if (this._passthrough) this._native.overrideMimeType(type) }
  BrokeredXHR.prototype.addEventListener = function (type, listener) {
    if (this._passthrough) return this._native.addEventListener(type, listener)
    ;(this._listeners[type] = this._listeners[type] || []).push(listener)
  }
  BrokeredXHR.prototype.removeEventListener = function (type, listener) {
    if (this._passthrough) return this._native.removeEventListener(type, listener)
    this._listeners[type] = (this._listeners[type] || []).filter(function (l) { return l !== listener })
  }
  BrokeredXHR.prototype._setState = function (state) { this.readyState = state; this._fire("readystatechange") }
  BrokeredXHR.prototype._fire = function (type) {
    var event = { type: type, target: this, currentTarget: this }
    var handler = this["on" + type]
    if (typeof handler === "function") handler.call(this, event)
    ;(this._listeners[type] || []).slice().forEach(function (listener) { listener.call(this, event) }, this)
  }
  window.XMLHttpRequest = BrokeredXHR

  if (navigator.sendBeacon) {
    var nativeBeacon = navigator.sendBeacon.bind(navigator)
    navigator.sendBeacon = function (url, data) {
      var target = absolute(url)
      if (!external(target)) return nativeBeacon(url, data)
      var bytes = typeof data === "string" ? new TextEncoder().encode(data).buffer : null
      brokered(target.href, "POST", {}, bytes).catch(function () {})
      return true
    }
  }

  // navigation and popups -----------------------------------------------------
  function navigate(url) {
    var target = absolute(url)
    if (!external(target)) return Promise.reject(new Error("blocked"))
    return request("navigate", { url: target.href })
  }

  window.open = function (url) {
    navigate(url).catch(function () {})
    return null
  }

  document.addEventListener("click", function (event) {
    var node = event.target && event.target.closest ? event.target.closest("a[href]") : null
    if (!node || event.defaultPrevented) return
    if (node.hasAttribute("download")) {
      var blob = blobs.get(node.href)
      if (blob) {
        event.preventDefault()
        request("download", { filename: node.getAttribute("download") || "download", blob: blob }).catch(function () {})
      } else if (/^data:/i.test(node.href)) {
        event.preventDefault()
        request("download", { filename: node.getAttribute("download") || "download", data_url: node.href }).catch(function () {})
      }
      return
    }
    if (external(absolute(node.href))) {
      event.preventDefault()
      navigate(node.href).catch(function () {})
    }
  }, true)

  // Self-navigation (location.href/assign/replace, meta refresh, form-less
  // redirects). The Navigation API reports every non-traverse navigation of
  // this frame before it happens, so an external destination becomes a
  // "navigate" request instead of a direct browser load. Chrome's embedder
  // frame-src allowlist is the enforcement below this shim; where the API is
  // missing the page is still confined by that allowlist.
  if (window.navigation && typeof window.navigation.addEventListener === "function") {
    window.navigation.addEventListener("navigate", function (event) {
      if (event.navigationType === "traverse" || !event.cancelable) return
      var destination = event.destination && event.destination.url ? absolute(event.destination.url) : null
      var here = absolute(location.href)
      if (!destination || !here) return
      if (!external(destination) || destination.origin === here.origin) return
      event.preventDefault()
      navigate(destination.href).catch(function () {})
    })
  }

  var createObjectURL = URL.createObjectURL.bind(URL)
  URL.createObjectURL = function (object) {
    var url = createObjectURL(object)
    if (object instanceof Blob) blobs.set(url, object)
    return url
  }

  // forms ---------------------------------------------------------------------
  function submitBrokered(form, submitter) {
    var action = absolute((submitter && submitter.getAttribute("formaction")) || form.getAttribute("action") || "")
    if (!external(action)) return false
    var method = ((submitter && submitter.getAttribute("formmethod")) || form.getAttribute("method") || "GET").toUpperCase()
    var params = new URLSearchParams()
    new FormData(form).forEach(function (value, name) { if (typeof value === "string") params.append(name, value) })
    var headers = {}
    var body = null
    var url = action.href
    if (method === "GET") {
      var target = new URL(action.href)
      params.forEach(function (value, name) { target.searchParams.set(name, value) })
      url = target.href
    } else {
      headers["content-type"] = "application/x-www-form-urlencoded"
      body = new TextEncoder().encode(params.toString()).buffer
    }
    brokered(url, method, headers, body, "form_submit").then(function (result) {
      form.dispatchEvent(new CustomEvent("syrus:form-result", { detail: { status: result.status, headers: result.headers, body: new TextDecoder().decode(fromBase64(result.body)) } }))
    }, function (error) {
      form.dispatchEvent(new CustomEvent("syrus:form-error", { detail: { code: error && error.code ? error.code : "denied" } }))
    })
    return true
  }

  document.addEventListener("submit", function (event) {
    if (event.defaultPrevented) return
    if (submitBrokered(event.target, event.submitter)) event.preventDefault()
  }, true)

  var nativeSubmit = HTMLFormElement.prototype.submit
  HTMLFormElement.prototype.submit = function () {
    if (!submitBrokered(this, null)) return nativeSubmit.call(this)
  }

  // clipboard ---------------------------------------------------------------------
  if (navigator.clipboard) {
    var clip = navigator.clipboard
    Object.defineProperty(navigator, "clipboard", {
      configurable: true,
      value: {
        writeText: function (text) { return request("clipboard_write", { text: String(text) }).then(function () {}) },
        readText: function () { return request("clipboard_read", {}).then(function (result) { return result.text }) },
        read: function () { return clip.read() },
        write: function (items) { return clip.write(items) }
      }
    })
  }

  // devices --------------------------------------------------------------------------
  function policyAllows(feature) {
    var policy = document.permissionsPolicy || document.featurePolicy
    return !!(policy && policy.allowsFeature && policy.allowsFeature(feature))
  }

  function ask(features) {
    var missing = features.filter(function (feature) { return !policyAllows(feature) })
    return missing.reduce(function (chain, feature) {
      return chain.then(function () { return request(feature, {}) })
    }, Promise.resolve()).then(function () {
      return Promise.reject(new DOMException("Permission requested; the preview reloads once it is granted.", "NotAllowedError"))
    }, function () {
      return Promise.reject(new DOMException("Permission denied", "NotAllowedError"))
    })
  }

  if (navigator.mediaDevices && navigator.mediaDevices.getUserMedia) {
    var nativeGetUserMedia = navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices)
    navigator.mediaDevices.getUserMedia = function (constraints) {
      var wanted = []
      if (constraints && constraints.video) wanted.push("camera")
      if (constraints && constraints.audio) wanted.push("microphone")
      if (wanted.every(policyAllows)) return nativeGetUserMedia(constraints)
      return ask(wanted)
    }
  }

  if (navigator.geolocation) {
    var geo = navigator.geolocation
    var geoNative = { get: geo.getCurrentPosition.bind(geo), watch: geo.watchPosition.bind(geo) }
    var geoDenied = function (error) { if (typeof error === "function") error({ code: 1, message: "Permission denied" }) }
    geo.getCurrentPosition = function (success, error, options) {
      if (policyAllows("geolocation")) return geoNative.get(success, error, options)
      ask(["geolocation"]).catch(function () { geoDenied(error) })
    }
    geo.watchPosition = function (success, error, options) {
      if (policyAllows("geolocation")) return geoNative.watch(success, error, options)
      ask(["geolocation"]).catch(function () { geoDenied(error) })
      return 0
    }
  }

  // blocked external assets ----------------------------------------------------------------
  document.addEventListener("securitypolicyviolation", function (event) {
    var directive = String(event.effectiveDirective || "")
    if (!/^(img|style|font|media)-src/.test(directive)) return
    var blocked = absolute(event.blockedURI)
    if (!external(blocked) || reportedOrigins[blocked.origin]) return
    reportedOrigins[blocked.origin] = true
    notice("blocked_resource", { origin: blocked.origin, directive: directive })
  })
})()
