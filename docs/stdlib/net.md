# Networking: sockets, URI and Net::HTTP

`TCPSocket`, `TCPServer`, `UDPSocket`, `Socket`, `URI` and `Net::HTTP` are
built in. `require 'socket'`, `'uri'` and `'net/http'` are accepted but not
needed. They follow Ruby's APIs; this page lists what is implemented.

Failures raise the Ruby exceptions: `Errno::ECONNREFUSED` and the other
`Errno` classes for system call failures, `SocketError` for a host name that
doesn't resolve, `IOError` for a closed socket, `EOFError` from `readline`
at end of stream, and `URI::InvalidURIError` for a malformed URI. In
[sandbox mode](../security.md), connections outside the network allow list
raise `SecurityError`.

## Sockets

```ruby
server = TCPServer.new("127.0.0.1", 0)      # port 0: any free port
port = server.addr[1]
client = TCPSocket.new("127.0.0.1", port)
conn = server.accept
client.puts "hello"
conn.gets                                   # => "hello\n"
[client, conn, server].each(&:close)

TCPSocket.open("example.com", 80) do |s|    # closed when the block ends
  s.write "HEAD / HTTP/1.0\r\n\r\n"
  s.read
end
```

The class tree follows Ruby: `IO` > `BasicSocket` > `IPSocket` >
`TCPSocket` > `TCPServer`, `IPSocket` > `UDPSocket`, and `BasicSocket` >
`Socket`.

| Constructor | Description |
|---|---|
| `TCPSocket.new(host, port)`, `TCPSocket.open(...) { \|s\| }` | Connect. `host` is a name, an IP literal, or `"localhost"` (always the IPv4 loopback); `port` an Integer or String. |
| `Socket.tcp(host, port) { \|s\| }` | The same, as Ruby's `Socket.tcp`. |
| `TCPServer.new(host = nil, port)` | Listen; `""` or `nil` for every address, port `0` for any free port. |
| `UDPSocket.new(family = Socket::AF_INET)` | An unbound datagram socket. |
| `Socket.gethostname` | This machine's host name. |
| `Socket.getaddress(host)` | The first address `host` resolves to, as a String. |

Constants: `Socket::AF_INET`, `AF_INET6`, `PF_INET`, `PF_INET6`,
`SOCK_STREAM`, `SOCK_DGRAM`, `IPPROTO_TCP`, `IPPROTO_UDP`.

### Socket methods

| Method | Description |
|---|---|
| `accept` | (`TCPServer`) Wait for a connection; returns a `TCPSocket`. |
| `listen(backlog)` | (`TCPServer`) Accepted for compatibility; the server already listens. |
| `bind(host, port)` | (`UDPSocket`) Bind to a local address; returns `0`. |
| `connect(host, port)` | (`UDPSocket`) Set the default destination for `send` and `recv`. |
| `read(length = nil)` | Read to end of stream, or exactly `length` bytes (fewer at the end; `nil` once there). |
| `readpartial(length)`, `recv(length)` | Up to `length` bytes, whatever is available, waiting for at least one. |
| `recvfrom(length)` | (`UDPSocket`) `[data, [family, port, host, address]]`. |
| `gets`, `readline` | The next line with its `"\n"`; `gets` is `nil` and `readline` raises `EOFError` at end of stream. |
| `readlines`, `each`, `each_line { \|line\| }` | The remaining lines. |
| `write(*strings)`, `print(*objects)`, `puts(*objects)`, `<<(object)` | Send data; `write` returns the bytes written and `<<` returns the socket. |
| `send(data, flags = 0)`, `send(data, flags, host, port)` | Send data; a `UDPSocket` can name the destination. |
| `flush`, `sync`, `sync=` | Sockets are unbuffered; these exist for compatibility. |
| `eof`, `eof?` | Whether the peer has finished sending. |
| `close_read`, `close_write`, `shutdown(how = :RDWR)` | Shut down one or both directions. |
| `close`, `closed?` | Close the socket. |
| `addr` | The local address: `["AF_INET", port, host, address]`. |
| `peeraddr` | The remote address, in the same form. |
| `fileno`, `to_i` | The file descriptor. |
| `inspect` | The class and address, or `#<TCPSocket:(closed)>`. |

## URI

```ruby
uri = URI("https://user@example.com:8443/docs/index.html?q=1#top")
uri.scheme        # => "https"
uri.host          # => "example.com"
uri.port          # => 8443
uri.path          # => "/docs/index.html"
uri.query         # => "q=1"
uri.request_uri   # => "/docs/index.html?q=1"
uri + "guide.html"                         # => #<URI::HTTPS https://user@example.com:8443/docs/guide.html>
URI.encode_www_form(q: "fola lang", page: 2) # => "q=fola+lang&page=2"
URI.decode_www_form("a=1&b=x+y")           # => [["a", "1"], ["b", "x y"]]
```

`URI(text)` and `URI.parse(text)` return a `URI::HTTP`, `URI::HTTPS` or
`URI::Generic` (for any other scheme, `mailto:`, or a relative reference).
`URI::HTTP.build(host:, port:, path:, query:, ...)` builds one from parts.

### Module functions

| Method | Description |
|---|---|
| `parse(text)` | Parse an absolute URI or relative reference. |
| `join(base, *refs)` | Resolve each reference against the previous result (RFC 3986). |
| `encode_www_form_component(text)`, `decode_www_form_component(text)` | Form encoding: unreserved characters are kept, a space is `+`. Decoding rejects a malformed `%` escape with `ArgumentError`. |
| `encode_uri_component(text)`, `decode_uri_component(text)` | The same, with a space as `%20`. |
| `encode_www_form(pairs)` | A query string from a Hash or Array of pairs; Array values repeat the key and `nil` writes the bare key. |
| `decode_www_form(query)` | `[[key, value], ...]`. |
| `encode(text)`, `escape(text)` | Percent-encode the characters not allowed anywhere in a URI. |
| `decode(text)`, `unescape(text)` | Decode `%XX` escapes, leaving malformed ones as they are. |

### URI methods

| Method | Description |
|---|---|
| `scheme`, `userinfo`, `user`, `password`, `host`, `port`, `path`, `query`, `fragment`, `opaque` | Components; `nil` when absent (`port` defaults to the scheme's). |
| `hostname` | The host without IPv6 brackets. |
| `scheme=`, `userinfo=`, `host=`, `hostname=`, `port=`, `path=`, `query=`, `fragment=` | Change a component in place. |
| `default_port` | The scheme's port (80, 443) or `nil`. |
| `request_uri` | The path and query for an HTTP request line (`"/"` for an empty path). |
| `absolute?`, `absolute`, `relative?` | Whether the URI has a scheme. |
| `hierarchical?` | Whether it has a `//authority` or path rather than an opaque part. |
| `+(ref)`, `merge(ref)` | Resolve `ref` against this URI. |
| `normalize` | Lowercase scheme and host, `/` for an empty HTTP path. |
| `==` | Equal after normalizing. |
| `to_s`, `inspect` | The URI text; `#<URI::HTTPS https://...>`. |

`URI::HTTP.default_port` and `URI::HTTPS.default_port` are 80 and 443.

## Net::HTTP

```ruby
Net::HTTP.get(URI("https://example.com/"))                 # the body
res = Net::HTTP.get_response(URI("https://example.com/"))
res.code                         # => "200"
res["content-type"]              # => "text/html; charset=UTF-8"
res.is_a?(Net::HTTPSuccess)      # => true

Net::HTTP.start("api.example.com", 443, use_ssl: true) do |http|
  req = Net::HTTP::Post.new("/v1/items", {"Content-Type" => "application/json"})
  req.body = JSON.generate({name: "fola"})
  http.request(req).body
end
```

Responses are read in full; chunked and gzip/deflate bodies are decoded.
HTTPS uses the system's trusted certificates.

### Class methods

| Method | Description |
|---|---|
| `get(uri, headers = {})`, `get(host, path, port = 80)` | The response body of a GET. |
| `get_response(uri, headers = {}) { \|res\| }` | The response object. |
| `get_print(uri)` | Print the body. |
| `post(uri, data, headers = {})`, `put(uri, data, headers = {})` | Send a body; returns the response. |
| `post_form(uri, params)` | POST a Hash as `application/x-www-form-urlencoded`. |
| `new(host, port = nil)` | A session object, not yet connected. |
| `start(host, port = nil, use_ssl: false, open_timeout:, read_timeout:, write_timeout:) { \|http\| }` | Start a session; with a block, finish it afterwards and return the block's value. |
| `default_port`, `http_default_port`, `https_default_port` | 80, 80 and 443. |

### Session methods

| Method | Description |
|---|---|
| `start { \|http\| }`, `finish`, `started?`, `active?` | Open and close the session. |
| `get(path, headers = {}) { \|chunk\| }`, `head(path, headers = {})`, `delete(path, headers = {})`, `options(path, headers = {})` | Send a request without a body. |
| `post(path, data, headers = {})`, `put(...)`, `patch(...)` | Send a request with a body. |
| `request_get(path, headers)`, `request_head(...)`, `request_post(path, data, headers)`, `request_put(...)` | The same, under their longer names. |
| `request(request, body = nil) { \|res\| }` | Send a `Net::HTTP::Get`/`Post`/... object. |
| `send_request(method, path, data = nil, headers = {})` | Send any method. |
| `address`, `port` | Where the session connects. |
| `use_ssl=`, `use_ssl?` | Use HTTPS. |
| `open_timeout`, `read_timeout`, `write_timeout`, `open_timeout=`, `read_timeout=`, `write_timeout=` | Timeouts in seconds. |
| `inspect` | `#<Net::HTTP host:port open=false>`. |

### Requests and responses

`Net::HTTP::Get`, `Head`, `Post`, `Put`, `Patch`, `Delete` and `Options`
take a path or URI and optional headers. A response is a
`Net::HTTPResponse` subclass named for its status (`Net::HTTPOK`,
`Net::HTTPNotFound`, ...) under the family classes `Net::HTTPInformation`,
`HTTPSuccess`, `HTTPRedirection`, `HTTPClientError` and `HTTPServerError`.

| Method | Description |
|---|---|
| `[](name)`, `[]=(name, value)` | A header, case-insensitively; setting replaces it. |
| `add_field(name, value)` | Add another value for a header. |
| `get_fields(name)` | Every value of a header, as an Array. |
| `delete(name)` | Remove a header. |
| `key?(name)` | Whether a header is present. |
| `each_header { \|name, value\| }`, `each`, `each_name { \|name\| }`, `each_key` | Iterate the headers (names lowercase). |
| `to_hash` | `{name => [values]}`. |
| `header` | The message itself (for Ruby compatibility). |
| `content_type`, `content_type=`, `set_content_type(type)` | The media type, without parameters. |
| `content_length` | The `Content-Length` as an Integer, or `nil`. |
| `basic_auth(user, password)` | (Requests) Set an `Authorization: Basic` header. |
| `set_form_data(params)`, `form_data=` | (Requests) A form-encoded body with its content type. |
| `body`, `body=`, `entity`, `read_body { \|chunk\| }` | The body. |
| `method`, `path`, `uri` | (Requests) The method, the request path, and the URI it was built from. |
| `request_body_permitted?`, `response_body_permitted?` | Whether the request (or its response) carries a body. |
| `code`, `message`, `msg`, `http_version` | (Responses) The status code as a String, the reason phrase, and `"1.1"`. |
| `value` | (Responses) `nil` for a success; otherwise raises `Net::HTTPClientException`, `Net::HTTPFatalError` or `Net::HTTPRetriableError` with the response. |
| `inspect` | `#<Net::HTTPOK 200 OK readbody=true>`, `#<Net::HTTP::Post POST>`. |
