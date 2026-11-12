# Fola::Web

`require 'fola/web'` loads a small, Rack-style web framework: an HTTP/1.1
parser and serializer, `Request` and `Response` objects, middleware
(`Builder`), a routing DSL (`Router`) with ERB-like templates, static
files, and WebSockets. An app is anything with `call(env)` that returns
`[status, headers, body]`.

```ruby
require 'fola/web'

app = Fola::Web::Router.new do
  use Fola::Web::Static, root: "public", urls: ["/assets"]
  views "views"

  get "/" do
    "home"
  end

  get "/users/:id" do |id|
    halt 404, "no such user" unless id == "7"
    render "users/show", user: id          # views/users/show.erb in views/layout.erb
  end

  post "/users" do
    status 201
    headers "location" => "/users/8"
    "created " + params["name"]
  end
end

Fola::Web.call(app, Fola::Web.env_for("/users/7"))   # => [200, {...}, [...]]

server = TCPServer.new("127.0.0.1", 3000)
loop do
  conn = server.accept
  Thread.new(conn) { |c| Fola::Web.handle(app, c) }
end
```

After `require 'fola/web'`, top-level `get "/" do ... end` (and the other
verbs) define routes on a default router, `Fola::Web.app`.

## Fola::Web

| Method | Description |
|---|---|
| `parse(bytes, defaults = {})` | Parse one HTTP/1.1 request into a Rack env Hash (`REQUEST_METHOD`, `PATH_INFO`, `QUERY_STRING`, `HTTP_*` headers, `fola.input` for the body, ...), merging `defaults` (such as `REMOTE_ADDR`). Returns `nil` when `bytes` holds only part of a request. A malformed request raises `Fola::Web::ParseError` (a `Fola::Web::Error`); `handle` answers it with the matching status (400, 413, 431, 501 or 505). |
| `env_for(url, method: "GET", params: nil, input: nil, content_type: nil, headers: {})` | A Rack env for testing an app without a socket; `params` become the query (GET) or a form body. |
| `call(app, env)` | Call an app (an object with `call`, a class, a Method, or a block), check its response, and return `[status, headers, body]`. |
| `handle(app, io)` | Serve every request on one connection (keep-alive and pipelining included), then run the WebSocket session if a route upgraded it. |
| `serialize(response, head = false)` | The HTTP/1.1 bytes for a `[status, headers, body]` triple; `head` omits the body. |
| `status_message(code)` | The reason phrase (`"I'm a teapot"`), or `nil`. |
| `app` | The default router top-level routes go to. |
| `escape_html(text)`, `h(text)` | Escape `& < > " '`. |
| `escape(text)`, `unescape(text)` | Form (`+` for space) percent-encoding. |
| `parse_query(query)` | A query string into nested params (`user[name]=a&tags[]=x`). |
| `build_query(params)` | The reverse of `parse_query`. |

## Request

`Fola::Web::Request.new(env)` or `Request.parse(bytes, defaults = {})`.

| Method | Description |
|---|---|
| `request_method`, `get?`, `post?`, `put?`, `patch?`, `delete?`, `head?`, `options?` | The method. |
| `path`, `fullpath`, `path_info`, `path_info=`, `script_name`, `script_name=`, `query_string` | The path (`script_name + path_info`), with the query (`fullpath`). |
| `scheme`, `ssl?`, `host`, `port`, `host_with_port`, `base_url`, `url` | Where the request was sent; `X-Forwarded-Proto` is honoured. |
| `params`, `[](name)` | Query and form parameters merged, nested by `[]` (`user[name]`). |
| `GET`, `query_params`, `POST`, `form_params` | Query parameters, form parameters. |
| `body`, `content_type`, `media_type`, `content_length`, `form_data?` | The request body and its type. |
| `cookies` | A Hash of cookie names to values (the first wins). |
| `headers` | Headers by their HTTP names (`"Content-Length"`). |
| `header(name)`, `get_header(env_key)`, `has_header?(env_key)`, `set_header(env_key, value)`, `delete_header(env_key)` | Read and change the env. |
| `user_agent`, `referer`, `referrer`, `xhr?`, `ip`, `keep_alive?`, `websocket?` | Common headers and flags. |
| `env` | The Rack env Hash. |
| `to_s`, `inspect` | `#<Fola::Web::Request PUT /accounts/7?...>`. |

## Response

`Fola::Web::Response.new(body = [], status = 200, headers = {}) { |res| }`.

| Method | Description |
|---|---|
| `status`, `status=`, `headers`, `body`, `body=`, `write(text)` | The parts of the response; `write` appends to the body. |
| `[](name)`, `[]=(name, value)`, `get_header`, `set_header`, `add_header`, `has_header?`, `delete_header` | Headers, case-insensitively. |
| `content_type`, `content_type=`, `content_length`, `location`, `location=` | Common headers. |
| `set_cookie(name, value_or_options)`, `delete_cookie(name, options = {})` | Cookies; options are `value:`, `path:`, `domain:`, `expires:`, `max_age:`, `secure:`, `http_only:`, `same_site:`. |
| `redirect(url, status = 302)` | Redirect. |
| `finish`, `to_a` | `[status, headers, body]`, with `content-length` set and the body dropped for statuses that have none. |
| `to_http(head = false)` | The serialized response. |
| `each { \|chunk\| }` | Yield the body chunks. |
| `ok?`, `successful?`, `redirect?`, `redirection?`, `not_found?`, `client_error?`, `server_error?`, `informational?`, `empty?` | Status classes. |
| `to_s`, `inspect` | `#<Fola::Web::Response 200 OK>`. |

## Builder (middleware)

```ruby
app = Fola::Web::Builder.new do |b|
  b.use Logger, "web"         # Logger.new(next_app, "web")
  b.run MyApp.new
end
```

`use(middleware, *args)` adds a middleware class (instantiated as
`middleware.new(next_app, *args)`), `run(app)` or `run { |env| }` sets the
innermost app, `call(env)` runs the chain, `to_app` returns the outermost
middleware, and `middleware` lists the classes in order.

## Router

`Fola::Web::Router.new { ... }` evaluates a routing DSL:

| Method | Description |
|---|---|
| `get`, `post`, `put`, `patch`, `delete`, `head`, `options` `(path) { \|*captures\| }` | A route. `:name` captures a segment (also within one: `/:slug.:format`), `*name` or `*` the rest of the path. Captures are passed to the block and merged into `params` (`params["splat"]` for unnamed splats). A GET route also answers HEAD. |
| `route(verbs, path) { }` | A route for several verbs. |
| `use(middleware, *args)` | Wrap the router in middleware, as `Builder#use`. |
| `not_found { }` | The response for paths no route matches (default 404). Unmatched verbs on a known path get 405 with `allow`. |
| `views(dir)`, `layout(name)`, `layout(false)` | Where templates live, and the default layout (`layout.erb` when present). |
| `routes` | `[[verb, path], ...]`. |
| `middleware`, `to_app`, `call(env)` | As for Builder. |

A route block runs in a `Fola::Web::Context` and may return a String, an
Integer status, `[status, body]`, `[status, headers, body]` or a
`Response`. The Context has:

| Method | Description |
|---|---|
| `params`, `request`, `response`, `env` | The request and the response being built. |
| `status(code)`, `headers(hash)`, `content_type(type)`, `body(text)` | Set parts of the response; `content_type :json` expands to a MIME type. |
| `halt(status = nil, headers = nil, body = nil)` | Stop and respond now. |
| `redirect(url, status = 302)` | Stop with a redirect. |
| `render(name, locals = {}, layout: nil)` | Render `views/name.erb` in the layout, with the Context as `self` (so `params`, `request` and instance variables work in templates). |
| `escape_html(text)`, `h(text)` | Escape HTML. |
| `websocket(protocols: []) { \|ws\| }` | Upgrade to a WebSocket and run the block with it (see below). |

## Static

`use Fola::Web::Static, root: "public", urls: ["/assets"], index:
"index.html", cache_control: "public, max-age=3600"` serves files under
`root` for paths starting with one of `urls` (default: every path), and
passes other requests (and missing files) through to the app. It refuses
paths that would leave `root`. `root` and `urls` read the settings back.

## Template

ERB-like templates: `<%= expr %>` (HTML-escaped), `<%== expr %>` (raw),
`<% code %>`, `<%# comment %>`, `<%%`/`%%>` for literal tags, and `-%>`/
`<%-` to trim surrounding whitespace.

| Method | Description |
|---|---|
| `Template.new(source, path = nil)`, `Template.load(path)` | Compile a template (once per set of local names; compiled templates are cached). |
| `render(locals = {}, scope = nil) { content }`, `result(...)` | Run it, with `self` as `scope` and `yield` giving the block's content. |
| `source`, `src`, `path` | The template text, the Fola code it compiles to, and its file. |
| `Template.cache_size`, `Template.clear_cache` | The compiled-template cache. |

## WebSocket

RFC 6455 WebSockets, on a `TCPSocket` or any object with `readpartial` and
`write`.

```ruby
get "/chat" do
  websocket do |ws|
    ws.each { |message| ws.send("echo: " + message) }
  end
end
```

| Method | Description |
|---|---|
| `WebSocket.websocket?(env)` | Whether a request asks to upgrade. |
| `WebSocket.handshake(env, protocols = [])` | The 101 response (with `Sec-WebSocket-Accept` and the chosen subprotocol), or a 426/400. |
| `WebSocket.accept_key(key)` | The `Sec-WebSocket-Accept` value for a key. |
| `WebSocket.new(io, client: false, protocol: nil)` | A session on `io`; `client: true` masks outgoing frames. |
| `WebSocket.encode_frame(payload, opcode: :text, mask: false)`, `WebSocket.decode_frame(bytes)` | Low-level framing. |
| `send(text)`, `text(text)`, `binary(bytes)`, `ping(data = "")`, `pong(data = "")` | Send a message or control frame. |
| `receive` | The next message (a String), or `nil` once closed; pings are answered automatically and fragments reassembled. |
| `message_type` | `:text` or `:binary`, for the last message received. |
| `each { \|message\| }` | Receive until the connection closes. |
| `close(code = 1000, reason = "")`, `closed?`, `close_code`, `close_reason` | Close, and why it closed. |
| `client?`, `protocol`, `io` | Session details. |
| `to_s`, `inspect` | `#<Fola::Web::WebSocket server>`, `#<Fola::Web::WebSocket client closed>`. |

Protocol violations (bad masking, invalid UTF-8, oversized frames) close
the connection with the matching status code.
