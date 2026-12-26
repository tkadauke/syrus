require "socket"

class RepositoryExecutionProbeRunner
  # Decides which backing services a repository needs and cannot reach, from
  # what the repository declares and a TCP connect, never from what a failed
  # command happened to print. A service counts as needed when its client gem
  # is locked in Gemfile.lock; it is missing when nothing accepts a connection
  # on its default local port.
  module ServiceProbe
    CONNECT_TIMEOUT = 1.0
    LOCKFILE_MAX_BYTES = 5.megabytes

    # service => [Gemfile.lock gem, default port]
    SERVICES = {
      "postgresql" => [ "pg", 5432 ],
      "mysql" => [ "mysql2", 3306 ],
      "redis" => [ "redis", 6379 ],
      "elasticsearch" => [ "elasticsearch", 9200 ]
    }.freeze

    module_function

    def missing(workspace_path, connector: method(:reachable?))
      needed(workspace_path).reject { |service| connector.call("127.0.0.1", SERVICES.fetch(service).last) }
    end

    def needed(workspace_path)
      return [] unless File.const_defined?(:NOFOLLOW)

      lockfile = File.join(workspace_path.to_s, "Gemfile.lock")
      contents = File.open(lockfile, File::RDONLY | File::NOFOLLOW) do |file|
        stat = file.stat
        next unless stat.file? && stat.size <= LOCKFILE_MAX_BYTES

        bytes = file.read(LOCKFILE_MAX_BYTES + 1)
        bytes if bytes.bytesize <= LOCKFILE_MAX_BYTES
      end
      return [] unless contents

      SERVICES.select { |_service, (gem_name, _port)| contents.match?(/^    #{Regexp.escape(gem_name)} \(/) }.keys
    rescue SystemCallError
      []
    end

    def reachable?(host, port)
      Socket.tcp(host, port, connect_timeout: CONNECT_TIMEOUT) { true }
    rescue SystemCallError, SocketError, IOError
      false
    end
  end
end
