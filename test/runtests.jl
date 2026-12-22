using Test
using HTTP
using JSON
using OAuth
using Sockets
using ModelContextProtocol

include("response_ids.jl")
include("protocol_negotiation.jl")
include("legacy_http_lifecycle.jl")
include("events.jl")
include("tool_arguments.jl")

@testset "Authentication parameter whitespace" begin
    for whitespace in (" ", "\t", " \t "), quoted in (false, true)
        metadata = "https://example.com/meta"
        value = quoted ? string('"', metadata, '"') : metadata
        header = "Bearer realm=\"api\", resource_metadata$(whitespace)=$(whitespace)$(value), scope$(whitespace)=\"openid profile\", Basic realm=\"other\""
        challenges = ModelContextProtocol.extract_auth_challenges(
            ModelContextProtocol.build_headers(["WWW-Authenticate" => header]))
        @test length(challenges) == 2
        @test challenges[1].challenge.scheme == "Bearer"
        @test challenges[1].resource_metadata == metadata
        @test challenges[1].scopes == ["openid", "profile"]
        @test challenges[2].challenge.scheme == "Basic"
        @test challenges[2].challenge.params["realm"] == "other"
    end
end

@testset "Padded authentication challenge tokens" begin
    for token in ("abc=", "abc==", "azAZ09-._~+/=="), whitespace in ("", " \t")
        parsed = ModelContextProtocol.parse_www_authenticate("Negotiate $token$whitespace, Basic realm=\"backup\"")
        @test length(parsed) == 2
        @test parsed[1].scheme == "Negotiate"
        @test parsed[1].token == token
        @test isempty(parsed[1].params)
        @test parsed[2].params["realm"] == "backup"
        single = only(ModelContextProtocol.parse_www_authenticate("Negotiate $token$whitespace"))
        @test single.token == token
        @test isempty(single.params)
    end
    params = only(ModelContextProtocol.parse_www_authenticate("Bearer realm = \"\", error = invalid_token"))
    @test params.token === nothing
    @test params.params == Dict("realm" => "", "error" => "invalid_token")
end

@testset "Authentication parameter case" begin
    challenges = ModelContextProtocol.extract_auth_challenges(
        ModelContextProtocol.build_headers([
            "WWW-Authenticate" => "Bearer RESOURCE_METADATA=\"https://example.test/Mixed\", SCOPE=\"OpenID Profile\", ReAlM=\"MiXeD\"",
        ]))
    @test length(challenges) == 1
    @test challenges[1].resource_metadata == "https://example.test/Mixed"
    @test challenges[1].scopes == ["OpenID", "Profile"]
    @test challenges[1].challenge.params["realm"] == "MiXeD"
end

mutable struct StubState
    headers::Vector{Dict{String,String}}
    cancellations::Vector{Dict{String,Any}}
    timeouts::Vector{Union{Nothing,Int}}
    log_levels::Vector{String}
    completion_requests::Vector{Dict{String,Any}}
end

StubState() = StubState(Dict{String,String}[], Dict{String,Any}[], Union{Nothing,Int}[], String[], Dict{String,Any}[])

function record_headers!(state::StubState, req::HTTP.Request)
    header_map = Dict{String,String}()
    for (name, value) in req.headers
        header_map[String(name)] = String(value)
    end
    push!(state.headers, header_map)
end

function start_mcp_test_server()
    config = MCPServerConfig(
        name="Stub MCP Server",
        version="0.1.0",
        description="Test server",
    )
    server = MCPServer(config)
    state = StubState()
    set_request_hook!(server) do req
        record_headers!(state, req)
    end
    echo_handler = function (context::MCPRequestContext, args::Dict{String,Any})
        push!(state.timeouts, context.timeout_ms)
        message = get(args, "message", "")
        return MCPToolResult(
            content=[MCPTextContent(text=String(message))],
            structured_content=(;),
            annotations=Dict("echoed" => true),
        )
    end
    register_tool!(
        server;
        name="echo",
        handler=echo_handler,
        title="Echo",
        description="Echo back input text",
        input_schema=Dict(
            "type" => "object",
            "properties" => Dict("message" => Dict("type" => "string")),
            "required" => ["message"],
        ),
        output_schema=Dict("type" => "object"),
        annotations=Dict("category" => "utility"),
    )
    prompt_handler = function (_::MCPRequestContext, args::Dict{String,Any})
        topic = get(args, "topic", "friend")
        return Dict("messages" => [
            Dict(
                "role" => "assistant",
                "content" => [Dict("type" => "text", "text" => "Hello $(topic)!")],
            ),
        ])
    end
    register_prompt!(
        server;
        name="hello_prompt",
        description="Greet the user",
        handler=prompt_handler,
    )
    resource_handler = function (_::MCPRequestContext, ::Dict{String,Any})
        return Dict("contents" => [
            Dict("type" => "text", "text" => "Hello from stub resource"),
        ])
    end
    register_resource!(
        server;
        uri="memory://welcome",
        title="Welcome Message",
        description="Static greeting",
        annotations=Dict("kind" => "greeting"),
        size=32,
        handler=resource_handler,
    )
    register_resource_template!(
        server;
        name="memory_template",
        description="Create memory resources",
        input_schema=Dict(
            "type" => "object",
            "properties" => Dict("name" => Dict("type" => "string")),
        ),
        handler=(::MCPRequestContext, args::Dict{String,Any}) -> Dict("uri" => string("memory://", get(args, "name", "template"))),
    )
    set_cancellation_handler!(server) do context, params
        session_id = context.session === nothing ? nothing : context.session.id
        push!(state.cancellations, Dict("sessionId" => session_id, "params" => params))
    end
    set_logging_handler!(server) do _context, level
        push!(state.log_levels, level)
    end
    set_completion_handler!(server) do _context, params
        push!(state.completion_requests, ModelContextProtocol.to_json_dict(params))
        prompt = get(params, "prompt", "")
        return Dict(
            "choices" => [
                Dict(
                    "id" => "choice-1",
                    "content" => [Dict("type" => "text", "text" => string("Echo:", " ", prompt))],
                ),
            ],
        )
    end
    http_server = serve_mcp_http(server; host="127.0.0.1", port=0, verbose=false)
    return state, http_server
end

stop_mcp_test_server(http_server::MCPHTTPServer) = stop_mcp_server(http_server)

function jsonrpc_http_request(method::String; id="1", params=Dict{String,Any}(), session_id=nothing)
    headers = [
        "Content-Type" => "application/json",
        "Accept" => "application/json, text/event-stream",
        "MCP-Protocol-Version" => ModelContextProtocol.DEFAULT_PROTOCOL_VERSION,
    ]
    session_id !== nothing && push!(headers, "MCP-Session-Id" => session_id)
    body = Dict{String,Any}("jsonrpc" => "2.0", "method" => method)
    id !== nothing && (body["id"] = id)
    isempty(params) || (body["params"] = params)
    return HTTP.Request("POST", "/v1/mcp", headers, codeunits(JSON.json(body)))
end

function static_raw_request(
    body::AbstractString;
    session_id=nothing,
    protocol_version=ModelContextProtocol.DEFAULT_PROTOCOL_VERSION,
)
    headers = ["Content-Type" => "application/json"]
    protocol_version !== nothing && push!(headers, "MCP-Protocol-Version" => protocol_version)
    session_id !== nothing && push!(headers, "MCP-Session-Id" => session_id)
    return HTTP.Request("POST", "/v1/mcp", headers, Vector{UInt8}(codeunits(body)))
end

Base.@kwdef struct StaticEchoArgs
    message::String=""
end

struct StaticEchoHandler end

function (::StaticEchoHandler)(
    ::ModelContextProtocol.StaticMCPRequestContext,
    arguments::JSON.JSONText,
)
    parsed = JSON.parse(arguments.value, StaticEchoArgs)
    parsed.message == "argument-error" && throw(ArgumentError("invalid message"))
    parsed.message == "internal-error" && error("unexpected failure")
    parsed.message == "invalid-result" && return ModelContextProtocol.StaticMCPToolResult(
        text="invalid",
        structured_content=JSON.JSONText("[]"),
    )
    parsed.message == "plain" && return ModelContextProtocol.StaticMCPToolResult(text="plain")
    return ModelContextProtocol.StaticMCPToolResult(
        text=parsed.message,
        structured_content=JSON.JSONText(JSON.json((; echoed=parsed.message))),
    )
end

function static_test_server()
    tool = ModelContextProtocol.StaticMCPTool(
        name="echo",
        title="Echo",
        description="Return the supplied message.",
        input_schema=JSON.JSONText(
            "{\"type\":\"object\",\"properties\":{\"message\":{\"type\":\"string\"}},\"required\":[\"message\"]}",
        ),
        annotations=JSON.JSONText("{\"readOnlyHint\":true}"),
        handler=StaticEchoHandler(),
    )
    return ModelContextProtocol.StaticMCPServer(
        [tool];
        name="Static Test",
        version="0.1.0",
        description="Static MCP test server.",
        instructions="Use the echo tool.",
    )
end

@testset "Static tools server" begin
    server = static_test_server()
    initialize = ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        jsonrpc_http_request(
            "initialize";
            id=1,
            params=Dict(
                "protocolVersion" => ModelContextProtocol.DEFAULT_PROTOCOL_VERSION,
                "capabilities" => Dict{String,Any}(),
                "clientInfo" => Dict("name" => "static-test", "version" => "0.1.0"),
            ),
        ),
    )
    @test initialize.status == 200
    session_id = HTTP.header(initialize, "MCP-Session-Id")
    @test !isempty(session_id)
    initialize_payload = JSON.parse(String(initialize.body))
    @test initialize_payload["id"] == 1
    @test initialize_payload["result"]["serverInfo"]["name"] == "Static Test"
    @test initialize_payload["result"]["capabilities"]["tools"]["listChanged"] == false

    initialize_notification = ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        static_raw_request("{\"jsonrpc\":\"2.0\",\"method\":\"initialize\"}"),
    )
    @test initialize_notification.status == 202
    @test length(server.sessions) == 1

    invalid_initialize = ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        static_raw_request(
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{}}}",
        ),
    )
    @test JSON.parse(String(invalid_initialize.body))["error"]["code"] == -32602
    @test length(server.sessions) == 1

    before_initialized = ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        jsonrpc_http_request("tools/list"; session_id),
    )
    @test before_initialized.status == 400

    initialized = ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        jsonrpc_http_request("notifications/initialized"; id=nothing, session_id),
    )
    @test initialized.status == 202

    listed = ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        jsonrpc_http_request("tools/list"; session_id),
    )
    @test listed.status == 200
    listed_payload = JSON.parse(String(listed.body))
    @test only(listed_payload["result"]["tools"])["name"] == "echo"
    @test only(listed_payload["result"]["tools"])["inputSchema"]["required"] == ["message"]

    called = ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        jsonrpc_http_request(
            "tools/call";
            session_id,
            params=Dict("name" => "echo", "arguments" => Dict("message" => "hello\n\"world\"")),
        ),
    )
    @test called.status == 200
    called_payload = JSON.parse(String(called.body))
    @test called_payload["result"]["structuredContent"] == Dict("echoed" => "hello\n\"world\"")
    @test called_payload["result"]["content"][1]["text"] == "hello\n\"world\""

    numeric_id = ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        static_raw_request(
            "{\"jsonrpc\":\"2.0\",\"id\":1.25e2,\"method\":\"ping\"}";
            session_id,
        ),
    )
    @test JSON.parse(String(numeric_id.body))["id"] == 125.0

    unknown = ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        jsonrpc_http_request(
            "tools/call";
            session_id,
            params=Dict("name" => "missing", "arguments" => Dict{String,Any}()),
        ),
    )
    @test JSON.parse(String(unknown.body))["error"]["code"] == -32602

    for body in (
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\\q\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1e,\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\u0001\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"} trailing",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"\\uD800\"}",
    )
        invalid = ModelContextProtocol.handle_static_jsonrpc_request(
            server,
            static_raw_request(body; session_id),
        )
        @test invalid.status == 400
        @test JSON.parse(String(invalid.body))["error"]["code"] == -32700
    end

    invalid_arguments = ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        static_raw_request(
            "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":[]}}";
            session_id,
        ),
    )
    @test JSON.parse(String(invalid_arguments.body))["error"]["code"] == -32602

    for (message, expected_code) in (("argument-error", -32602), ("internal-error", -32603))
        failed = ModelContextProtocol.handle_static_jsonrpc_request(
            server,
            jsonrpc_http_request(
                "tools/call";
                session_id,
                params=Dict("name" => "echo", "arguments" => Dict("message" => message)),
            ),
        )
        @test JSON.parse(String(failed.body))["error"]["code"] == expected_code
    end

    invalid_result = ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        jsonrpc_http_request(
            "tools/call";
            session_id,
            params=Dict("name" => "echo", "arguments" => Dict("message" => "invalid-result")),
        ),
    )
    @test JSON.parse(String(invalid_result.body))["error"]["code"] == -32603

    plain_result = ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        jsonrpc_http_request(
            "tools/call";
            session_id,
            params=Dict("name" => "echo", "arguments" => Dict("message" => "plain")),
        ),
    )
    @test !haskey(JSON.parse(String(plain_result.body))["result"], "structuredContent")

    call_notification = ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        static_raw_request(
            "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{\"name\":\"missing\"}}";
            session_id,
        ),
    )
    @test call_notification.status == 202

    known_call_notification = ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        static_raw_request(
            "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"message\":\"internal-error\"}}}";
            session_id,
        ),
    )
    @test known_call_notification.status == 202

    stream = ModelContextProtocol.handle_static_stream_request(
        server,
        HTTP.Request("GET", "/v1/mcp"),
    )
    @test stream.status == 405

    deleted = ModelContextProtocol.handle_static_session_delete(
        server,
        HTTP.Request("DELETE", "/v1/mcp", ["MCP-Session-Id" => session_id]),
    )
    @test deleted.status == 204
end

const STATIC_WIDGET_URI = "ui://static-test/card"
# Exercises JSON escaping: quotes, backslash, newline, tab, a control byte,
# a closing script tag, and multi-byte Unicode including U+2028.
const STATIC_WIDGET_HTML = "<!doctype html>\n<html><body data-x=\"1\">\n<script>const s = \"</script>\";\tback\\slash \u0001 é 🎾  </script>\n</body></html>\n"

@testset "Static request context keeps the request type" begin
    request = static_raw_request("{}")
    context = ModelContextProtocol.StaticMCPRequestContext(request=request, session_id="")
    @test fieldtype(typeof(context), :request) === typeof(request)
    @test context.request === request
end

struct StaticAppHandler
    kind::String
end

function (handler::StaticAppHandler)(
    context::ModelContextProtocol.StaticMCPRequestContext,
    arguments::JSON.JSONText,
)
    handler.kind == "bad-meta" &&
        return ModelContextProtocol.StaticMCPToolResult(text="bad", meta=JSON.JSONText("[]"))
    return ModelContextProtocol.StaticMCPToolResult(
        text="card",
        structured_content=JSON.JSONText(JSON.json((;
            session_id=context.session_id,
            target=context.request.target,
            arguments=JSON.parse(arguments.value),
        ))),
        meta=JSON.JSONText("{\"trace\":\"abc\"}"),
    )
end

function static_app_server(; kwargs...)
    card = ModelContextProtocol.StaticMCPTool(
        name="card",
        description="Show a card.",
        output_schema=JSON.JSONText("{\"type\":\"object\"}"),
        meta=ModelContextProtocol.static_ui_tool_meta(STATIC_WIDGET_URI),
        handler=StaticAppHandler("card"),
    )
    bad_meta = ModelContextProtocol.StaticMCPTool(name="bad-meta", handler=StaticAppHandler("bad-meta"))
    widget = ModelContextProtocol.StaticMCPResource(
        uri=STATIC_WIDGET_URI,
        name="card",
        title="Card",
        description="Card widget.",
        mime_type=ModelContextProtocol.MCP_APP_HTML_MIME_TYPE,
        text=STATIC_WIDGET_HTML,
        meta=JSON.JSONText("{\"ui\":{\"prefersBorder\":true}}"),
    )
    notes = ModelContextProtocol.StaticMCPResource(
        uri="file:///notes.txt",
        name="notes",
        mime_type="text/plain",
        text="plain notes",
    )
    return ModelContextProtocol.StaticMCPServer(
        [card, bad_meta];
        name="Static Apps",
        version="1.0.0",
        resources=[widget, notes],
        extensions=ModelContextProtocol.static_ui_extensions(),
        supported_protocol_versions=["2025-06-18"],
        kwargs...,
    )
end

static_initialize_body(version) = JSON.json(Dict(
    "jsonrpc" => "2.0",
    "id" => 1,
    "method" => "initialize",
    "params" => Dict(
        "protocolVersion" => version,
        "capabilities" => Dict{String,Any}(),
        "clientInfo" => Dict("name" => "static-test", "version" => "0.1.0"),
    ),
))

static_body(method; id=1, params=nothing) = JSON.json(
    params === nothing ? Dict("jsonrpc" => "2.0", "id" => id, "method" => method) :
    Dict("jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params),
)

static_payload(response) = JSON.parse(String(copy(response.body)))

function static_initialized_session(server; protocol_version=ModelContextProtocol.DEFAULT_PROTOCOL_VERSION)
    init = ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        static_raw_request(static_initialize_body(protocol_version); protocol_version=nothing),
    )
    session_id = HTTP.header(init, "MCP-Session-Id")
    ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        static_raw_request("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"; session_id),
    )
    return session_id
end

@testset "Static server construction" begin
    tool(; kwargs...) = ModelContextProtocol.StaticMCPTool(; name="t", handler=StaticAppHandler("card"), kwargs...)
    resource(; kwargs...) = ModelContextProtocol.StaticMCPResource(; uri="ui://r", name="r", mime_type="text/plain", text="x", kwargs...)
    build(; tools=[tool()], kwargs...) = ModelContextProtocol.StaticMCPServer(tools; name="s", version="1", kwargs...)

    @test build().missing_protocol_header === :ignore
    @test !build().stateless
    @test build(; protocol_version="2025-11-25", supported_protocol_versions=["2025-06-18", "2025-11-25"]).protocol_versions ==
          ["2025-11-25", "2025-06-18"]
    @test_throws ArgumentError build(; tools=[tool(output_schema=JSON.JSONText("[]"))])
    @test_throws ArgumentError build(; tools=[tool(meta=JSON.JSONText("null"))])
    @test_throws ArgumentError build(; resources=[resource(), resource()])
    @test_throws ArgumentError build(; resources=[resource(uri="")])
    @test_throws ArgumentError build(; resources=[resource(meta=JSON.JSONText("1"))])
    @test_throws ArgumentError build(; resources=[resource(text=String(UInt8[0xff, 0xfe]))])
    @test_throws ArgumentError build(; extensions=JSON.JSONText("[]"))
    @test_throws ArgumentError build(; supported_protocol_versions=[ModelContextProtocol.PROTOCOL_VERSION_2026_07_28])
    @test_throws ArgumentError build(; protocol_version=ModelContextProtocol.PROTOCOL_VERSION_2026_07_28)
    @test_throws ArgumentError build(; missing_protocol_header=:sometimes)
    @test build(; missing_protocol_header="WARN").missing_protocol_header === :warn

    # Positional constructors from before meta fields existed.
    positional_tool = ModelContextProtocol.StaticMCPTool(
        "p", StaticAppHandler("card"), nothing, nothing, JSON.JSONText("{}"), JSON.JSONText("{}"),
    )
    @test positional_tool.output_schema === nothing && positional_tool.meta.value == "{}"
    @test positional_tool.listed
    @test ModelContextProtocol.StaticMCPTool("t", StaticAppHandler("card"), nothing, nothing,
        JSON.JSONText("{}"), JSON.JSONText("{}"), nothing, JSON.JSONText("{}")).listed
    positional_result = ModelContextProtocol.StaticMCPToolResult("t", JSON.JSONText("null"), false)
    @test positional_result.meta.value == "{}"
end

@testset "Static server MCP Apps" begin
    @test JSON.parse(ModelContextProtocol.static_ui_tool_meta(STATIC_WIDGET_URI).value) ==
          ModelContextProtocol.ui_tool_meta(STATIC_WIDGET_URI)
    @test JSON.parse(ModelContextProtocol.static_ui_tool_meta(STATIC_WIDGET_URI; visibility=["app"]).value) ==
          ModelContextProtocol.ui_tool_meta(STATIC_WIDGET_URI; visibility=["app"])
    @test JSON.parse(ModelContextProtocol.static_ui_extensions().value) ==
          ModelContextProtocol.ui_extension_capability()["extensions"]

    server = static_app_server()
    init = ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        static_raw_request(static_initialize_body("2025-06-18"); protocol_version=nothing),
    )
    @test init.status == 200
    @test HTTP.header(init, "MCP-Protocol-Version") == "2025-06-18"
    result = static_payload(init)["result"]
    @test result["protocolVersion"] == "2025-06-18"
    @test result["capabilities"]["resources"] == Dict("listChanged" => false)
    @test result["capabilities"]["extensions"] == Dict(
        ModelContextProtocol.MCP_APPS_EXTENSION_ID => Dict("mimeTypes" => [ModelContextProtocol.MCP_APP_HTML_MIME_TYPE]),
    )

    for (requested, expected) in (("1999-01-01", "2025-11-25"), ("2025-11-25", "2025-11-25"))
        negotiated = ModelContextProtocol.handle_static_jsonrpc_request(
            server,
            static_raw_request(static_initialize_body(requested); protocol_version=nothing),
        )
        @test static_payload(negotiated)["result"]["protocolVersion"] == expected
        @test HTTP.header(negotiated, "MCP-Protocol-Version") == expected
    end

    session_id = static_initialized_session(server)
    call(body) = ModelContextProtocol.handle_static_jsonrpc_request(server, static_raw_request(body; session_id))

    tools = static_payload(call(static_body("tools/list")))["result"]["tools"]
    card = only(filter(t -> t["name"] == "card", tools))
    @test card["_meta"] == ModelContextProtocol.ui_tool_meta(STATIC_WIDGET_URI)
    @test card["outputSchema"] == Dict("type" => "object")
    bad_meta = only(filter(t -> t["name"] == "bad-meta", tools))
    @test !haskey(bad_meta, "_meta")
    @test !haskey(bad_meta, "outputSchema")

    called = static_payload(call(static_body("tools/call"; params=Dict("name" => "card", "arguments" => Dict("id" => 7)))))["result"]
    @test called["_meta"] == Dict("trace" => "abc")
    @test called["structuredContent"] ==
          Dict("session_id" => session_id, "target" => "/v1/mcp", "arguments" => Dict("id" => 7))
    @test only(called["content"])["text"] == "card"
    @test static_payload(call(static_body("tools/call"; params=Dict("name" => "bad-meta"))))["error"]["code"] == -32603

    listed = static_payload(call(static_body("resources/list")))["result"]["resources"]
    @test length(listed) == 2
    @test listed[1] == Dict(
        "uri" => STATIC_WIDGET_URI,
        "name" => "card",
        "title" => "Card",
        "description" => "Card widget.",
        "mimeType" => ModelContextProtocol.MCP_APP_HTML_MIME_TYPE,
        "_meta" => Dict("ui" => Dict("prefersBorder" => true)),
    )
    @test listed[2] == Dict("uri" => "file:///notes.txt", "name" => "notes", "mimeType" => "text/plain")

    read_response = call(static_body("resources/read"; params=Dict("uri" => STATIC_WIDGET_URI)))
    @test read_response.status == 200
    contents = only(static_payload(read_response)["result"]["contents"])
    @test contents["text"] == STATIC_WIDGET_HTML
    @test contents["uri"] == STATIC_WIDGET_URI
    @test contents["mimeType"] == ModelContextProtocol.MCP_APP_HTML_MIME_TYPE
    @test contents["_meta"] == Dict("ui" => Dict("prefersBorder" => true))
    @test !haskey(only(static_payload(call(static_body("resources/read"; params=Dict("uri" => "file:///notes.txt"))))["result"]["contents"]), "_meta")

    missing_resource = static_payload(call(static_body("resources/read"; params=Dict("uri" => "ui://missing"))))
    @test missing_resource["error"]["code"] == -32002
    @test missing_resource["error"]["message"] == "Resource not found"
    @test missing_resource["error"]["data"] == Dict("uri" => "ui://missing")
    for params in (nothing, Dict{String,Any}(), Dict("uri" => 1), Dict("uri" => ""), [STATIC_WIDGET_URI])
        invalid = static_payload(call(static_body("resources/read"; params)))
        @test invalid["error"]["code"] == -32602
    end
    @test static_payload(call(static_body("resources/templates/list")))["result"] == Dict("resourceTemplates" => Any[])
    @test static_payload(call(static_body("ping")))["result"] == Dict{String,Any}()
    @test static_payload(call(static_body("prompts/list")))["error"]["code"] == -32601

    plain = ModelContextProtocol.StaticMCPServer(
        [ModelContextProtocol.StaticMCPTool(name="t", handler=StaticAppHandler("card"))];
        name="Plain",
        version="1",
    )
    plain_init = static_payload(ModelContextProtocol.handle_static_jsonrpc_request(
        plain,
        static_raw_request(static_initialize_body("2025-06-18"); protocol_version=nothing),
    ))["result"]
    @test plain_init["protocolVersion"] == "2025-11-25"
    @test plain_init["capabilities"] == Dict("tools" => Dict("listChanged" => false))

    @testset "listed flag, per-request tool_filter, and lazy resource_reader" begin
        tools = [
            ModelContextProtocol.StaticMCPTool(name="public_a", handler=StaticAppHandler("card"), listed=true),
            ModelContextProtocol.StaticMCPTool(name="public_b", handler=StaticAppHandler("card"), listed=true),
            ModelContextProtocol.StaticMCPTool(name="hidden_c", handler=StaticAppHandler("card"), listed=false),
        ]
        lazy_res = ModelContextProtocol.StaticMCPResource(
            uri="ui://lazy/widget", name="widget", mime_type=ModelContextProtocol.MCP_APP_HTML_MIME_TYPE,
            text="", meta=JSON.JSONText("{\"ui\":{\"prefersBorder\":true}}"),
        )
        srv = ModelContextProtocol.StaticMCPServer(tools; name="Filtered", version="1",
            resources=[lazy_res], stateless=true)

        # Default tools/list excludes listed=false tools, but tools/call still invokes them.
        default_names = [t["name"] for t in static_payload(ModelContextProtocol.handle_static_jsonrpc_request(
            srv, static_raw_request(static_body("tools/list"))))["result"]["tools"]]
        @test default_names == ["public_a", "public_b"]
        hidden_call = static_payload(ModelContextProtocol.handle_static_jsonrpc_request(
            srv, static_raw_request(static_body("tools/call"; params=Dict("name" => "hidden_c")))))["result"]
        @test only(hidden_call["content"])["text"] == "card"

        # Per-request tool_filter narrows listed tools without rebuilding the server.
        filtered_names = [t["name"] for t in static_payload(ModelContextProtocol.handle_static_jsonrpc_request(
            srv, static_raw_request(static_body("tools/list"));
            tool_filter=(tool, ctx) -> tool.name == "public_b" && ctx.request.target == "/v1/mcp"))["result"]["tools"]]
        @test filtered_names == ["public_b"]

        # Discovery and permission are independent. Exercise both without
        # changing the server between callers.
        calls = Ref(0)
        count_call = function (_, _)
            calls[] += 1
            return ModelContextProtocol.StaticMCPToolResult(text="ran")
        end
        private_tool = ModelContextProtocol.StaticMCPTool(name="private", handler=count_call, listed=false)
        private_srv = ModelContextProtocol.StaticMCPServer([private_tool]; name="Private", version="1", stateless=true)
        function filtered_call(filter; name="private", version=ModelContextProtocol.DEFAULT_PROTOCOL_VERSION)
            req = static_raw_request(static_body("tools/call"; id="r1", params=Dict("name" => name));
                                     protocol_version=version)
            return ModelContextProtocol.handle_static_jsonrpc_request(private_srv, req; tool_filter=filter)
        end
        denied = filtered_call((_, _) -> false)
        @test denied.status == 200
        @test HTTP.header(denied, "Content-Type") == "application/json"
        @test static_payload(denied)["id"] == "r1"
        @test static_payload(denied)["error"]["code"] == -32602
        broken = (_, _) -> error("internal filter details")
        @test static_payload(filtered_call(broken; name="missing")) == static_payload(denied)
        failed = filtered_call(broken)
        @test static_payload(failed)["error"]["code"] == -32603
        @test !occursin("internal filter details", String(copy(failed.body)))
        @test filtered_call(broken; version="unsupported").status == 400
        @test calls[] == 0
        permitted = filtered_call((t, ctx) -> ctx.request.target == "/v1/mcp" && t.name == "private")
        @test only(static_payload(permitted)["result"]["content"])["text"] == "ran"
        @test calls[] == 1

        # filter_calls=false filters tools/list only so tool handlers can enforce
        # their own authorization and return domain-specific errors.
        unfiltered_call = ModelContextProtocol.handle_static_jsonrpc_request(
            private_srv,
            static_raw_request(static_body("tools/call"; id="r2", params=Dict("name" => "private")));
            tool_filter=(_, _) -> false,
            filter_calls=false,
        )
        @test only(static_payload(unfiltered_call)["result"]["content"])["text"] == "ran"
        @test calls[] == 2
        # tool_filter is not even invoked on tools/call when filter_calls=false.
        unfiltered_broken = ModelContextProtocol.handle_static_jsonrpc_request(
            private_srv,
            static_raw_request(static_body("tools/call"; id="r3", params=Dict("name" => "private")));
            tool_filter=broken,
            filter_calls=false,
        )
        @test only(static_payload(unfiltered_broken)["result"]["content"])["text"] == "ran"
        @test calls[] == 3
        # Unknown tool names still fail with -32602 when filter_calls=false.
        unfiltered_missing = ModelContextProtocol.handle_static_jsonrpc_request(
            private_srv,
            static_raw_request(static_body("tools/call"; id="r4", params=Dict("name" => "missing")));
            tool_filter=(_, _) -> false,
            filter_calls=false,
        )
        @test static_payload(unfiltered_missing)["error"]["code"] == -32602
        # tools/list still applies tool_filter when filter_calls=false.
        list_still_filtered = [t["name"] for t in static_payload(ModelContextProtocol.handle_static_jsonrpc_request(
            srv, static_raw_request(static_body("tools/list"));
            tool_filter=(tool, _) -> tool.name == "public_a",
            filter_calls=false))["result"]["tools"]]
        @test list_still_filtered == ["public_a"]
        for filter in (broken, (_, _) -> nothing)
            failed_list = ModelContextProtocol.handle_static_jsonrpc_request(
                srv, static_raw_request(static_body("tools/list")); tool_filter=filter)
            @test failed_list.status == 200
            @test static_payload(failed_list)["error"]["code"] == -32603
        end
        notification = ModelContextProtocol.handle_static_jsonrpc_request(
            srv, static_raw_request(JSON.json((; jsonrpc="2.0", method="tools/list"))); tool_filter=broken)
        @test notification.status == 202
        @test isempty(notification.body)

        for text in (String(UInt8[0xff]), nothing)
            invalid = ModelContextProtocol.handle_static_jsonrpc_request(
                srv, static_raw_request(static_body("resources/read"; params=Dict("uri" => lazy_res.uri)));
                resource_reader=(_, _) -> text)
            @test static_payload(invalid)["error"]["code"] == -32603
        end

        # Lazy resource_reader renders content on demand while preserving protocol errors.
        rendered = static_payload(ModelContextProtocol.handle_static_jsonrpc_request(
            srv, static_raw_request(static_body("resources/read"; params=Dict("uri" => "ui://lazy/widget")));
            resource_reader=(res, ctx) -> "<html>" * res.name * ":" * ctx.request.target * "</html>"))["result"]
        @test only(rendered["contents"])["text"] == "<html>widget:/v1/mcp</html>"
        @test only(rendered["contents"])["_meta"] == Dict("ui" => Dict("prefersBorder" => true))

        # Unknown URI still returns -32002 without calling resource_reader; reader errors return -32603.
        reader_called = Ref(false)
        missing_lazy = static_payload(ModelContextProtocol.handle_static_jsonrpc_request(
            srv, static_raw_request(static_body("resources/read"; params=Dict("uri" => "ui://lazy/nope")));
            resource_reader=(res, ctx) -> (reader_called[] = true; "x")))
        @test !reader_called[]
        @test missing_lazy["error"]["code"] == -32002

        failed_lazy = static_payload(ModelContextProtocol.handle_static_jsonrpc_request(
            srv, static_raw_request(static_body("resources/read"; params=Dict("uri" => "ui://lazy/widget")));
            resource_reader=(res, ctx) -> error("boom")))
        @test failed_lazy["error"]["code"] == -32603
    end
end

@testset "Static server protocol header policy" begin
    tools_list = static_body("tools/list")
    for policy in (:ignore, :warn, :error)
        server = static_app_server(; missing_protocol_header=policy)
        session_id = static_initialized_session(server)
        with_header = ModelContextProtocol.handle_static_jsonrpc_request(
            server, static_raw_request(tools_list; session_id, protocol_version="2025-06-18"))
        @test with_header.status == 200
        unsupported = ModelContextProtocol.handle_static_jsonrpc_request(
            server, static_raw_request(tools_list; session_id, protocol_version="2024-11-05"))
        @test unsupported.status == 400
        @test static_payload(unsupported)["error"]["code"] == -32600

        missing_request = static_raw_request(tools_list; session_id, protocol_version=nothing)
        if policy === :error
            missing_header = ModelContextProtocol.handle_static_jsonrpc_request(server, missing_request)
            @test missing_header.status == 400
            @test static_payload(missing_header)["error"]["code"] == -32600
            @test static_payload(missing_header)["id"] == 1
        elseif policy === :warn
            missing_header = @test_logs (:warn, r"MCP-Protocol-Version") ModelContextProtocol.handle_static_jsonrpc_request(server, missing_request)
            @test missing_header.status == 200
        else
            missing_header = @test_logs ModelContextProtocol.handle_static_jsonrpc_request(server, missing_request)
            @test missing_header.status == 200
        end
    end
end

@testset "Static server stateless mode" begin
    server = static_app_server(; stateless=true)
    init = ModelContextProtocol.handle_static_jsonrpc_request(
        server,
        static_raw_request(static_initialize_body("2025-11-25"); protocol_version=nothing),
    )
    @test init.status == 200
    @test !HTTP.hasheader(init, "MCP-Session-Id")
    @test isempty(server.sessions)

    # A fresh server stands in for a restarted or second machine: no initialize,
    # no session, no initialized notification.
    for target in (server, static_app_server(; stateless=true))
        @test static_payload(ModelContextProtocol.handle_static_jsonrpc_request(
            target, static_raw_request(static_body("ping"))))["result"] == Dict{String,Any}()
        listed = ModelContextProtocol.handle_static_jsonrpc_request(target, static_raw_request(static_body("tools/list")))
        @test listed.status == 200
        @test length(static_payload(listed)["result"]["tools"]) == 2
        called = static_payload(ModelContextProtocol.handle_static_jsonrpc_request(
            target,
            static_raw_request(static_body("tools/call"; params=Dict("name" => "card", "arguments" => Dict{String,Any}()))),
        ))["result"]
        @test called["structuredContent"]["session_id"] == ""
        read_response = static_payload(ModelContextProtocol.handle_static_jsonrpc_request(
            target, static_raw_request(static_body("resources/read"; params=Dict("uri" => STATIC_WIDGET_URI)))))
        @test only(read_response["result"]["contents"])["text"] == STATIC_WIDGET_HTML
        @test isempty(target.sessions)
    end

    for notification in ("notifications/initialized", "notifications/cancelled")
        accepted = ModelContextProtocol.handle_static_jsonrpc_request(
            server, static_raw_request("{\"jsonrpc\":\"2.0\",\"method\":\"$(notification)\"}"))
        @test accepted.status == 202
        @test isempty(accepted.body)
    end

    stray_session = ModelContextProtocol.handle_static_jsonrpc_request(
        server, static_raw_request(static_body("tools/list"); session_id="not-issued"))
    @test stray_session.status == 200

    deleted = ModelContextProtocol.handle_static_session_delete(
        server, HTTP.Request("DELETE", "/v1/mcp", ["MCP-Session-Id" => "anything"]))
    @test deleted.status == 405
    stream = ModelContextProtocol.handle_static_stream_request(server, HTTP.Request("GET", "/v1/mcp"))
    @test stream.status == 405
    @test HTTP.header(stream, "Allow") == "POST"

    stateful = static_app_server()
    @test ModelContextProtocol.handle_static_jsonrpc_request(
        stateful, static_raw_request(static_body("tools/list"))).status == 400
    @test ModelContextProtocol.handle_static_jsonrpc_request(
        stateful, static_raw_request(static_body("tools/list"); session_id="not-issued")).status == 404
    @test HTTP.header(ModelContextProtocol.handle_static_stream_request(stateful, HTTP.Request("GET", "/v1/mcp")), "Allow") ==
          "POST, DELETE"
end

function stub_protected_resource(base::String)
    return JSON.json(Dict(
        "resource" => string(base, "/resource"),
        "authorization_servers" => [string(base, "/issuer")],
        "scopes_supported" => ["openid", "profile"],
    ))
end

function start_auth_stub_server()
    router = HTTP.Router()
    HTTP.register!(router, "GET", "/.well-known/auth-required.json", req -> begin
        host = HTTP.header(req, "Host")
        base = string("http://", host)
        header = "Bearer realm=\"api\", resource_metadata = \"$(base)/.well-known/protected-resource\", scope = \"openid profile\""
        HTTP.Response(401, ["WWW-Authenticate" => header], "")
    end)
    HTTP.register!(router, "GET", "/.well-known/protected-resource", req -> begin
        host = HTTP.header(req, "Host")
        base = string("http://", host)
        HTTP.Response(200, ["Content-Type" => "application/json"], stub_protected_resource(base))
    end)
    server = HTTP.serve!(router, "127.0.0.1", 0; verbose=false)
    port = ModelContextProtocol.bound_http_port(server)
    base = "http://127.0.0.1:$(port)"
    return server, base
end

stop_auth_stub_server(server) = close(server)

@testset "Session stores" begin
    shared_store = InMemorySessionStore()
    config = MCPServerConfig(name="Shared Store Server", version="0.1.0", session_store=shared_store)
    server_a = MCPServer(config)
    server_b = MCPServer(config)

    init_response = ModelContextProtocol.handle_jsonrpc_request(
        server_a,
        jsonrpc_http_request(
            "initialize";
            id="init",
            params=Dict(
                "protocolVersion" => ModelContextProtocol.DEFAULT_PROTOCOL_VERSION,
                "capabilities" => Dict(
                    "sampling" => Dict{String,Any}(),
                ),
                "clientInfo" => Dict("name" => "store-test", "version" => "0.1.0"),
            ),
        ),
    )
    session_id = HTTP.header(init_response, "MCP-Session-Id")
    @test init_response.status == 200
    @test !isempty(session_id)
    @test length(ModelContextProtocol.list_sessions(shared_store)) == 1

    initialized_response = ModelContextProtocol.handle_jsonrpc_request(
        server_b,
        jsonrpc_http_request("notifications/initialized"; id=nothing, session_id),
    )
    @test initialized_response.status == 202
    session = ModelContextProtocol.find_session(shared_store, session_id)
    @test session !== nothing
    @test session.initialized
    @test session.client_info == Dict(
        "name" => "store-test",
        "version" => "0.1.0",
    )
    @test session.client_capabilities == Dict(
        "sampling" => Dict{String,Any}(),
    )

    ping_response = ModelContextProtocol.handle_jsonrpc_request(
        server_a,
        jsonrpc_http_request("ping"; id="ping", session_id),
    )
    @test ping_response.status == 200
    ping_payload = JSON.parse(String(ping_response.body))
    @test ping_payload["result"] == Dict{String,Any}()

    event_id = ModelContextProtocol.enqueue_server_event!(server_b, session_id, "message", Dict("text" => "shared"))
    @test event_id == "1"
    stream_response = ModelContextProtocol.handle_stream_request(
        server_a,
        HTTP.Request(
            "GET",
            "/v1/mcp",
            [
                "Accept" => "text/event-stream",
                "MCP-Protocol-Version" => ModelContextProtocol.DEFAULT_PROTOCOL_VERSION,
                "MCP-Session-Id" => session_id,
            ],
            UInt8[],
        ),
    )
    @test stream_response.status == 200
    streamed_session = ModelContextProtocol.find_session(shared_store, session_id)
    @test streamed_session !== nothing
    @test isempty(streamed_session.pending_events)
    @test streamed_session.event_sequence == 1

    delete_response = ModelContextProtocol.handle_session_delete(
        server_b,
        HTTP.Request(
            "DELETE",
            "/v1/mcp",
            [
                "MCP-Protocol-Version" => ModelContextProtocol.DEFAULT_PROTOCOL_VERSION,
                "MCP-Session-Id" => session_id,
            ],
            UInt8[],
        ),
    )
    @test delete_response.status == 202
    @test ModelContextProtocol.find_session(shared_store, session_id) === nothing
end

@testset "verbose logging preserves message bodies" begin
    text = "{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"result\":{}}"
    for wrap in (identity, x -> @view(x[:]), x -> codeunits(String(x)))
        body = wrap(collect(codeunits(text)))
        expected = collect(body)
        @test ModelContextProtocol.client_request_body_text(body) == text
        @test body == expected
        response = HTTP.Response(200, [], body)
        @test ModelContextProtocol.client_response_body_text(response; streaming=false) == text
        @test response.body == expected
    end
    @test ModelContextProtocol.client_request_body_text(nothing) == ""
    @test ModelContextProtocol.client_request_body_text(text) == text
    _state, http_server = start_mcp_test_server()
    try
        redirect_stdout(devnull) do
            discovery = discover_server(base_url(http_server); verbose=true)
            client = prepare_manual_client(discovery; config=MCPClientConfig(verbose=true))
            init = initialize_client!(client)
            @test init["serverInfo"]["name"] == "Stub MCP Server"
            @test client.initialized
            @test isempty(ping(client))
            @test !isempty(list_tools(client))
            terminate_session!(client)
        end
    finally
        stop_mcp_test_server(http_server)
    end
end

@testset "MCP client over HTTP" begin
    state, http_server = start_mcp_test_server()
    base = base_url(http_server)
    try
        discovery = discover_server(base)
        @test discovery.default_transport !== nothing
        client = prepare_manual_client(discovery; headers=["X-Test" => "alpha"])
        manifest_entry = discovery.manifest["model_context_protocols"][1]
        @test manifest_entry["capabilities"]["tools"] isa AbstractDict

        init = initialize_client!(client; capabilities=Dict("tools" => Dict("listChanged" => true)))
        @test get(init, "serverInfo", Dict())["name"] == "Stub MCP Server"
        @test haskey(get(init, "capabilities", Dict()), "tools")
        @test !haskey(init, "sessionId")
        @test client.session_id !== nothing
        @test client.initialized
        @test isempty(ping(client))

        log_events = Dict{String,Any}[]
        resource_events = Dict{String,Any}[]
        tool_list_changes = String[]
        client_requests = String[]

        register_notification_handler!(client, "notifications/message", (__, _, params) -> begin
            payload = params isa AbstractDict ? ModelContextProtocol.to_json_dict(params) : Dict{String,Any}("value" => params)
            push!(log_events, payload)
            nothing
        end)
        register_notification_handler!(client, "notifications/resources/updated", (__, _, params) -> begin
            payload = params isa AbstractDict ? ModelContextProtocol.to_json_dict(params) : Dict{String,Any}("value" => params)
            push!(resource_events, payload)
            nothing
        end)
        register_notification_handler!(client, "notifications/tools/list_changed", (__, _, __) -> begin
            push!(tool_list_changes, "tools")
            nothing
        end)
        register_request_handler!(client, "sampling/createMessage", (__, method, params, id) -> begin
            @test method == "sampling/createMessage"
            @test id == "server-request-1"
            @test haskey(params, "messages")
            push!(client_requests, String(id))
            Dict(
                "role" => "assistant",
                "content" => [Dict("type" => "text", "text" => "sampled")],
                "model" => "stub-model",
            )
        end)

        tools = list_tools(client; timeout_ms=5000)
        @test length(get(tools, "tools", [])) == 1
        tool_info = tools["tools"][1]
        @test tool_info["annotations"]["category"] == "utility"
        @test tool_info["outputSchema"]["type"] == "object"
        @test any(h -> get(h, "Mcp-Timeout-Ms", "") == "5000", state.headers)

        echo = call_tool(client, "echo"; arguments=Dict("message" => "hello world"), timeout_ms=2500)
        content = echo["content"][1]["text"]
        @test content == "hello world"
        @test echo["annotations"]["echoed"]
        @test state.timeouts[end] == 2500

        prompts = list_prompts(client)
        @test prompts["prompts"][1]["name"] == "hello_prompt"

        prompt = get_prompt(client, "hello_prompt"; arguments=Dict("topic" => "Julia"))
        @test occursin("Julia", prompt["messages"][1]["content"][1]["text"])

        resources = list_resources(client)
        @test resources["resources"][1]["uri"] == "memory://welcome"
        @test resources["resources"][1]["title"] == "Welcome Message"
        @test resources["resources"][1]["annotations"]["kind"] == "greeting"
        @test resources["resources"][1]["size"] == 32

        resource = read_resource(client, "memory://welcome")
        @test resource["contents"][1]["text"] == "Hello from stub resource"

        @test any(h -> get(h, "X-Test", "") == "alpha", state.headers)
        @test any(h -> any(lowercase(k) == "mcp-protocol-version" && v == ModelContextProtocol.DEFAULT_PROTOCOL_VERSION for (k, v) in h), state.headers)
        @test any(h -> any(lowercase(k) == "mcp-session-id" && !isempty(v) for (k, v) in h), state.headers)
        @test any(h -> any(lowercase(k) == "accept" && occursin("text/event-stream", lowercase(v)) for (k, v) in h), state.headers)

        enqueue_server_event!(http_server.server, client.session_id, "message", Dict("text" => "queued"))
        stream_resp = open_event_stream(client)
        stream_headers = Dict{String,String}(lowercase(String(k)) => String(v) for (k, v) in stream_resp.headers)
        @test stream_resp.status == 200
        @test stream_headers["content-type"] == "text/event-stream"
        @test stream_headers["mcp-session-id"] == client.session_id
        body_str = String(stream_resp.body)
        @test occursin("retry: 15000", body_str)
        @test occursin("event: message", body_str)
        @test occursin("data: {\"text\":\"queued\"}", body_str)

        stream_resp2 = open_event_stream(client)
        body_str2 = String(stream_resp2.body)
        @test occursin("event: heartbeat", body_str2)

        listener = start_event_listener!(client; poll_interval=0.1)
        try
            log_message!(http_server.server; message="test-event", level="warning", session_id=client.session_id)
            @test timedwait(
                () -> any(
                    evt -> get(evt, "level", "") == "warning" && get(evt, "data", "") == "test-event",
                    log_events,
                ),
                5.0;
                pollint=0.05,
            ) == :ok

            result_level = set_log_level!(client, "debug")
            @test result_level["level"] == "debug"
            @test !isempty(state.log_levels)
            @test state.log_levels[end] == "debug"

            register_tool!(
                http_server.server;
                name="reverse",
                description="Reverse input text",
                handler=(::MCPRequestContext, args::Dict{String,Any}) -> Dict(
                    "content" => [Dict("type" => "text", "text" => reverse(String(get(args, "message", ""))))],
                ),
            )
            @test timedwait(() -> !isempty(tool_list_changes), 5.0; pollint=0.05) == :ok

            paged = list_tools(client; limit=1)
            @test length(get(paged, "tools", [])) == 1
            @test haskey(paged, "nextCursor")
            next_cursor = paged["nextCursor"]
            paged2 = list_tools(client; cursor=next_cursor)
            @test length(get(paged2, "tools", [])) >= 1

            templates = list_resource_templates(client)
            @test !isempty(get(templates, "resourceTemplates", []))
            @test templates["resourceTemplates"][1]["name"] == "memory_template"

            sub = subscribe_resource(client, "memory://welcome")
            @test isempty(sub)
            unsub = unsubscribe_resource(client, "memory://welcome")
            @test isempty(unsub)
            subscribe_resource(client, "memory://welcome")
            notify_resource_updated!(http_server.server, "memory://welcome"; annotations=Dict("kind" => "greeting"))
            @test timedwait(
                () -> any(evt -> evt["uri"] == "memory://welcome", resource_events),
                5.0;
                pollint=0.05,
            ) == :ok

            enqueue_server_event!(
                http_server.server,
                client.session_id,
                "jsonrpc",
                Dict(
                    "jsonrpc" => "2.0",
                    "id" => "server-request-1",
                    "method" => "sampling/createMessage",
                    "params" => Dict("messages" => Any[]),
                ),
            )
            request_stream = open_event_stream(client)
            for event in ModelContextProtocol.parse_sse_events(String(request_stream.body))
                ModelContextProtocol.handle_sse_event!(client, event)
            end
            @test client_requests == ["server-request-1"]

            completion = completion_complete(client; prompt="hello")
            @test completion["choices"][1]["content"][1]["text"] == "Echo: hello"
            @test !isempty(state.completion_requests)
            @test state.completion_requests[end]["prompt"] == "hello"
        finally
            stop_event_listener!(client)
        end

        cancel_request(client, "req-1"; reason="no-op")
        @test !isempty(state.cancellations)
        cancel_entry = state.cancellations[end]
        @test cancel_entry["sessionId"] == client.session_id
        @test cancel_entry["params"]["requestId"] == "req-1"

        attach_token!(client, "Bearer rawtoken")
        list_tools(client)
        @test any(h -> get(h, "Authorization", "") == "Bearer rawtoken", state.headers)
        @test Base.get_extension(ModelContextProtocol, :ModelContextProtocolOAuthExt) !== nothing
        token_data = JSON.Object(Dict{String,Any}("access_token" => "stubtoken", "token_type" => "Bearer"))
        token = OAuth.TokenResponse(token_data)
        attach_token!(client, token)
        list_tools(client)
        @test any(h -> get(h, "Authorization", "") == "Bearer stubtoken", state.headers)
        response = terminate_session!(client)
        @test response.status in (200, 202, 204, 405)
        @test client.session_id === nothing
    finally
        stop_mcp_test_server(http_server)
    end
end

@testset "HTTP transport edge cases" begin
    @test ModelContextProtocol.normalize_host_for_origin("[::1]:4321") == "[::1]"
    @test ModelContextProtocol.is_loopback_host("[::1]:4321")

    _state, http_server = start_mcp_test_server()
    base = base_url(http_server)
    try
        discovery = discover_server(base)
        client = prepare_manual_client(discovery)
        ModelContextProtocol.jsonrpc_call(
            client,
            "initialize";
            params=Dict(
                "protocolVersion" => ModelContextProtocol.DEFAULT_PROTOCOL_VERSION,
                "capabilities" => Dict{String,Any}(),
                "clientInfo" => Dict("name" => "edge-test", "version" => "0.1.0"),
            ),
        )
        @test client.session_id !== nothing

        body = JSON.json(Dict("jsonrpc" => "2.0", "id" => "edge-1", "method" => "ping"))
        response = HTTP.request(
            "POST",
            client.transport.url;
            headers=[
                "Content-Type" => "application/json",
                "Accept" => "application/json, text/event-stream",
                "MCP-Protocol-Version" => ModelContextProtocol.DEFAULT_PROTOCOL_VERSION,
                "MCP-Session-Id" => client.session_id,
            ],
            body=body,
            status_exception=false,
        )
        @test response.status == 200
        payload = JSON.parse(String(response.body))
        @test payload["error"]["code"] == -32002
        @test occursin("not initialized", payload["error"]["message"])

        stale_session_id = client.session_id
        ModelContextProtocol.delete_session!(http_server.server, stale_session_id)
        stale_body = JSON.json(Dict(
            "jsonrpc" => "2.0",
            "id" => "stale-resource",
            "method" => "resources/read",
            "params" => Dict("uri" => "memory://example"),
        ))
        stale_response = HTTP.request(
            "POST",
            client.transport.url;
            headers=[
                "Content-Type" => "application/json",
                "Accept" => "application/json, text/event-stream",
                "MCP-Protocol-Version" => ModelContextProtocol.DEFAULT_PROTOCOL_VERSION,
                "MCP-Session-Id" => stale_session_id,
            ],
            body=stale_body,
            status_exception=false,
        )
        @test stale_response.status == 404
        stale_payload = JSON.parse(String(stale_response.body))
        @test stale_payload["error"]["code"] == -32001
        @test occursin("Unknown MCP session", stale_payload["error"]["message"])
    finally
        stop_mcp_test_server(http_server)
    end
end

@testset "Discovery auth challenges" begin
    server, base = start_auth_stub_server()
    try
        err = try
            discover_server(base; path="/.well-known/auth-required.json")
            nothing
        catch e
            e
        end
        @test err isa MCPAuthenticationRequired
        challenge = err.challenges[1]
        @test challenge.resource_metadata == string(base, "/.well-known/protected-resource")
        @test "openid" in challenge.scopes
    finally
        stop_auth_stub_server(server)
    end
end

@testset "MCP Apps" begin
    @testset "capability helpers" begin
        caps = ui_extension_capability()
        @test caps["extensions"][MCP_APPS_EXTENSION_ID]["mimeTypes"] == [MCP_APP_HTML_MIME_TYPE]
        merged = add_ui_extension_capability!(Dict{String,Any}("logging" => Dict{String,Any}()))
        @test haskey(merged, "logging")
        @test merged["extensions"][MCP_APPS_EXTENSION_ID]["mimeTypes"] == [MCP_APP_HTML_MIME_TYPE]
        existing = Dict{String,Any}("extensions" => Dict{String,Any}("acme/other" => Dict{String,Any}()))
        add_ui_extension_capability!(existing)
        @test haskey(existing["extensions"], "acme/other")
        @test haskey(existing["extensions"], MCP_APPS_EXTENSION_ID)
    end

    @testset "tool and resource meta" begin
        meta = ui_tool_meta("ui://acme/card")
        @test meta["ui"]["resourceUri"] == "ui://acme/card"
        @test meta["ui/resourceUri"] == "ui://acme/card"
        @test meta["ui"]["visibility"] == ["model", "app"]
        app_only = ui_tool_meta("ui://acme/card"; visibility=["app"])
        @test app_only["ui"]["visibility"] == ["app"]
        no_uri = ui_tool_meta()
        @test !haskey(no_uri, "ui/resourceUri")
        rmeta = ui_resource_meta()
        @test rmeta["ui"]["prefersBorder"] === true
        @test rmeta["ui"]["displayMode"] == "inline"
    end

    @testset "protocol version negotiation" begin
        server = MCPServer(name="apps", version="1.0.0", supported_protocol_versions=["2025-06-18"])
        session = ModelContextProtocol.MCPSession(id="s")
        respond(version) = ModelContextProtocol.initialize_response(server, session, Dict{String,Any}("protocolVersion" => version))["protocolVersion"]
        @test respond("2025-06-18") == "2025-06-18"
        @test respond(ModelContextProtocol.DEFAULT_PROTOCOL_VERSION) == ModelContextProtocol.DEFAULT_PROTOCOL_VERSION
        @test respond("1999-01-01") == ModelContextProtocol.DEFAULT_PROTOCOL_VERSION
        no_params = ModelContextProtocol.initialize_response(server, session, Dict{String,Any}())
        @test no_params["protocolVersion"] == ModelContextProtocol.DEFAULT_PROTOCOL_VERSION
        @test isempty(session.client_info)
        @test isempty(session.client_capabilities)
        malformed_params = ModelContextProtocol.initialize_response(
            server,
            session,
            Dict{String,Any}(
                "clientInfo" => "not-an-object",
                "capabilities" => ["not-an-object"],
            ),
        )
        @test malformed_params["protocolVersion"] == ModelContextProtocol.DEFAULT_PROTOCOL_VERSION
        @test isempty(session.client_info)
        @test isempty(session.client_capabilities)
    end

    @testset "bilateral MCP Apps capability" begin
        capabilities = ui_extension_capability()
        server = MCPServer(name="apps", version="1.0.0", capabilities=capabilities)
        positional_session = ModelContextProtocol.MCPSession(
            "positional",
            false,
            0,
            ModelContextProtocol.MCPEvent[],
            Set{String}(),
        )
        @test isempty(positional_session.client_info)
        @test isempty(positional_session.client_capabilities)
        session = ModelContextProtocol.MCPSession(
            id="apps-client",
            client_info=Dict("name" => "apps-host", "version" => "1.0.0"),
            client_capabilities=capabilities,
        )
        @test ModelContextProtocol.supports_mcp_apps_ui(server, session)
        @test !ModelContextProtocol.supports_mcp_apps_ui(
            server,
            session;
            mime_type="text/html",
        )
        @test !ModelContextProtocol.supports_mcp_apps_ui(server, nothing)

        server_only = ModelContextProtocol.MCPSession(id="server-only")
        @test !ModelContextProtocol.supports_mcp_apps_ui(server, server_only)
        client_only_server = MCPServer(name="client-only", version="1.0.0")
        @test !ModelContextProtocol.supports_mcp_apps_ui(client_only_server, session)

        context = MCPRequestContext(
            server,
            HTTP.Request("POST", "/v1/mcp"),
            "tools/call",
            1,
            Dict{String,Any}(),
            session,
            nothing,
        )
        @test ModelContextProtocol.supports_mcp_apps_ui(context)

        initialize_params = Dict{String,Any}(
            "clientInfo" => Dict("name" => "copy-test"),
            "capabilities" => ui_extension_capability(),
        )
        copied_session = ModelContextProtocol.MCPSession(id="copy-test")
        ModelContextProtocol.initialize_response(server, copied_session, initialize_params)
        push!(
            initialize_params["capabilities"]["extensions"][MCP_APPS_EXTENSION_ID]["mimeTypes"],
            "text/html",
        )
        initialize_params["clientInfo"]["name"] = "mutated"
        @test copied_session.client_info["name"] == "copy-test"
        @test copied_session.client_capabilities["extensions"][MCP_APPS_EXTENSION_ID]["mimeTypes"] ==
              [MCP_APP_HTML_MIME_TYPE]

        for malformed in Any[
            Dict("extensions" => true),
            Dict("extensions" => Dict(MCP_APPS_EXTENSION_ID => true)),
            Dict(
                "extensions" => Dict(
                    MCP_APPS_EXTENSION_ID => Dict("mimeTypes" => "text/html"),
                ),
            ),
            Dict(
                "extensions" => Dict(
                    MCP_APPS_EXTENSION_ID => Dict("mimeTypes" => ["text/html"]),
                ),
            ),
        ]
            malformed_session = ModelContextProtocol.MCPSession(
                id="malformed",
                client_capabilities=malformed,
            )
            @test !ModelContextProtocol.supports_mcp_apps_ui(server, malformed_session)
        end

        restored = ModelContextProtocol.session_from_dict(
            ModelContextProtocol.session_to_dict(session),
        )
        @test restored.client_info == session.client_info
        @test restored.client_capabilities == session.client_capabilities
        @test ModelContextProtocol.supports_mcp_apps_ui(server, restored)

        legacy = ModelContextProtocol.session_from_dict(Dict("id" => "legacy"))
        @test isempty(legacy.client_info)
        @test isempty(legacy.client_capabilities)
        @test !ModelContextProtocol.supports_mcp_apps_ui(server, legacy)

        malformed_persisted = ModelContextProtocol.session_from_dict(
            Dict(
                "id" => "malformed-persisted",
                "clientInfo" => "not-an-object",
                "clientCapabilities" => Dict(nothing => true),
            ),
        )
        @test isempty(malformed_persisted.client_info)
        @test isempty(malformed_persisted.client_capabilities)
    end

    @testset "mcp_app_html shell" begin
        html = mcp_app_html(
            app_name="acme-card",
            app_version="2.0.0",
            body="<main id=\"app\"></main>",
            css=".card{padding:16px}",
            script="mcpApp.onRender(function(data){document.getElementById('app').textContent=String(data);});",
        )
        for needle in (
            "<!doctype html>",
            "\"name\":\"acme-card\"",
            "\"version\":\"2.0.0\"",
            "\"protocolVersion\":\"$(MCP_APPS_UI_PROTOCOL_VERSION)\"",
            "ui/initialize",
            "appInfo",
            "appCapabilities",
            "ui/notifications/initialized",
            "ui/notifications/tool-result",
            "ui/notifications/size-changed",
            "ev.source !== window.parent",
            "tools/call",
            ".card{padding:16px}",
            "<main id=\"app\"></main>",
        )
            @test occursin(needle, html)
        end
        with_head = mcp_app_html(
            app_name="acme-card",
            body="<main></main>",
            head="<link rel=\"preconnect\" href=\"https://fonts.googleapis.com\">",
            css="@import url('https://fonts.googleapis.com/css2?family=Inter');",
        )
        @test occursin("<meta name=\"color-scheme\" content=\"light dark\">", with_head)
        @test occursin("<link rel=\"preconnect\"", with_head)
        # @import stays first in the stylesheet so it remains valid CSS
        @test occursin("<style>\n@import", with_head)
        @test_throws ArgumentError mcp_app_html(app_name="x", body="", script="var a=\"</script>\";")
        @test_throws ArgumentError mcp_app_html(app_name="x", body="", script="var a=\"</SCRIPT>\";")
        @test_throws ArgumentError mcp_app_html(app_name="x", body="", css="/*</style>*/")
        @test_throws ArgumentError mcp_app_html(app_name="x", body="", css="/*</STYLE>*/")
        @test_throws ArgumentError mcp_app_html(app_name="x", body="<script>var a=1;</script>")
        special = "snow 雪 \0 \t \n \r \b \f \\ \" \u2028 \u2029 <"
        html = mcp_app_html(app_name=special, title="a&b", lang="en", body="", head="<meta name='test'>")
        config = split(split(html, "window.__MCP_APP_CONFIG__="; limit=2)[2], ";\n"; limit=2)[1]
        @test JSON.parse(config)["name"] == special
        @test !occursin('<', config)
        @test !occursin('\u2028', config) && !occursin('\u2029', config)
        @test occursin("<title>a&amp;b</title>", html)
        @test ModelContextProtocol.html_escape("&<>\"'") == "&amp;&lt;&gt;&quot;&#39;"
        @test_throws ArgumentError mcp_app_html(app_name="test", body="x</ScRiPt>")
        escaped_config = mcp_app_html(
            app_name="x</script><img onerror=1>",
            app_version="1.0</script>",
            body="<main></main>",
            lang="en\" onload=\"1",
        )
        @test !occursin("</script><img", escaped_config)
        @test occursin("\\u003c/script>", escaped_config)
        @test occursin("<html lang=\"en&quot; onload=&quot;1\">", escaped_config)
    end

    @testset "widget-backed server end to end" begin
        server = MCPServer(
            name="Apps Stub Server",
            version="0.1.0",
            capabilities=ui_extension_capability(),
            supported_protocol_versions=["2025-06-18"],
            missing_protocol_header=:ignore,
        )
        card = register_ui_resource!(
            server;
            uri="ui://apps-stub/card",
            html=mcp_app_html(app_name="apps-stub-card", body="<main id=\"app\"></main>"),
            name="apps-stub-card",
            title="Apps Stub Card",
            description="Test widget",
        )
        @test card isa MCPUIResource
        @test_throws ArgumentError register_ui_resource!(server; uri="https://not-ui", html="x")
        register_tool!(
            server;
            name="card-data",
            description="Returns data rendered by the card widget.",
            input_schema=Dict{String,Any}("type" => "object"),
            meta=ui_tool_meta(card),
            handler=(context, args) -> MCPToolResult(
                content=ui_tool_content("Card summary", card),
                structured_content=Dict{String,Any}("greeting" => "hi"),
            ),
        )
        http_server = serve_mcp_http(server; host="127.0.0.1", port=0)
        base = base_url(http_server)
        try
            discovery = discover_server(base)
            client = prepare_manual_client(discovery)
            init = initialize_client!(client; protocol_version="2025-06-18")
            @test init["protocolVersion"] == "2025-06-18"
            @test init["capabilities"]["extensions"][MCP_APPS_EXTENSION_ID]["mimeTypes"] == [MCP_APP_HTML_MIME_TYPE]

            tools = list_tools(client)
            tool = only(filter(t -> t["name"] == "card-data", tools["tools"]))
            @test tool["_meta"]["ui"]["resourceUri"] == "ui://apps-stub/card"
            @test tool["_meta"]["ui/resourceUri"] == "ui://apps-stub/card"

            resources = list_resources(client)
            resource = only(filter(r -> r["uri"] == "ui://apps-stub/card", resources["resources"]))
            @test resource["mimeType"] == MCP_APP_HTML_MIME_TYPE
            @test resource["_meta"]["ui"]["displayMode"] == "inline"

            contents = read_resource(client, "ui://apps-stub/card")
            entry = only(contents["contents"])
            @test entry["uri"] == "ui://apps-stub/card"
            @test entry["mimeType"] == MCP_APP_HTML_MIME_TYPE
            @test occursin("ui/initialize", entry["text"])

            result = call_tool(client, "card-data"; arguments=Dict{String,Any}())
            @test result["structuredContent"]["greeting"] == "hi"
            @test result["content"][1]["type"] == "text"
            embedded = result["content"][2]
            @test embedded["type"] == "resource"
            @test embedded["resource"]["uri"] == "ui://apps-stub/card"
            @test embedded["resource"]["mimeType"] == MCP_APP_HTML_MIME_TYPE
            @test embedded["resource"]["text"] == card.html
        finally
            stop_mcp_server(http_server)
        end
    end
end

@testset "Spec compliance fixes" begin
    @testset "deterministic list ordering and error codes" begin
        server = MCPServer(name="Order Server", version="0.1.0")
        for name in ("zeta", "alpha", "mid")
            register_tool!(
                server;
                name=name,
                handler=(::MCPRequestContext, ::Dict{String,Any}) -> Dict("content" => [Dict("type" => "text", "text" => name)]),
            )
        end
        for name in ("z_prompt", "a_prompt")
            register_prompt!(
                server;
                name=name,
                handler=(::MCPRequestContext, ::Dict{String,Any}) -> Dict("messages" => Any[]),
            )
        end
        for uri in ("memory://z", "memory://a")
            register_resource!(
                server;
                uri=uri,
                handler=(::MCPRequestContext, ::Dict{String,Any}) -> Dict("contents" => Any[]),
            )
        end

        init = ModelContextProtocol.handle_jsonrpc_request(
            server,
            jsonrpc_http_request(
                "initialize";
                id="init",
                params=Dict(
                    "protocolVersion" => ModelContextProtocol.DEFAULT_PROTOCOL_VERSION,
                    "capabilities" => Dict{String,Any}(),
                ),
            ),
        )
        session_id = HTTP.header(init, "MCP-Session-Id")
        ModelContextProtocol.handle_jsonrpc_request(
            server,
            jsonrpc_http_request("notifications/initialized"; id=nothing, session_id),
        )
        respond(method; params=Dict{String,Any}()) = JSON.parse(String(ModelContextProtocol.handle_jsonrpc_request(
            server,
            jsonrpc_http_request(method; params, session_id),
        ).body))

        listed = respond("tools/list")
        @test [t["name"] for t in listed["result"]["tools"]] == ["alpha", "mid", "zeta"]
        prompts = respond("prompts/list")
        @test [p["name"] for p in prompts["result"]["prompts"]] == ["a_prompt", "z_prompt"]
        resources = respond("resources/list")
        @test [r["uri"] for r in resources["result"]["resources"]] == ["memory://a", "memory://z"]

        unknown_tool = respond("tools/call"; params=Dict{String,Any}("name" => "missing"))
        @test unknown_tool["error"]["code"] == -32602
        unknown_prompt = respond("prompts/get"; params=Dict{String,Any}("name" => "missing"))
        @test unknown_prompt["error"]["code"] == -32602
        unknown_resource = respond("resources/read"; params=Dict{String,Any}("uri" => "memory://missing"))
        @test unknown_resource["error"]["code"] == -32002
    end

    @testset "streamed POST responses ($(repr(eol)) line endings)" for eol in ("\n", "\r\n", "\r")
        router = HTTP.Router()
        HTTP.register!(router, "POST", "/mcp", req -> begin
            payload = JSON.parse(String(req.body))
            method = get(payload, "method", "")
            id = get(payload, "id", nothing)
            if method == "initialize"
                body = JSON.json(Dict(
                    "jsonrpc" => "2.0",
                    "id" => id,
                    "result" => Dict(
                        "protocolVersion" => ModelContextProtocol.DEFAULT_PROTOCOL_VERSION,
                        "capabilities" => Dict{String,Any}(),
                        "serverInfo" => Dict("name" => "Streamed Stub", "version" => "0.1.0"),
                    ),
                ))
                return HTTP.Response(200, ["Content-Type" => "application/json", "MCP-Session-Id" => "streamed-session"], body)
            elseif id === nothing
                return HTTP.Response(202)
            else
                notification = JSON.json(Dict(
                    "jsonrpc" => "2.0",
                    "method" => "notifications/message",
                    "params" => Dict("level" => "info", "data" => "stream-note"),
                ))
                response = JSON.json(Dict(
                    "jsonrpc" => "2.0",
                    "id" => id,
                    "result" => Dict("tools" => [Dict("name" => "streamed")]),
                ))
                body = string(
                    ": ping", eol, eol,
                    "event: message", eol, "data: ", notification, eol, eol,
                    "data: ", response, eol, eol,
                )
                return HTTP.Response(200, ["Content-Type" => "text/event-stream"], body)
            end
        end)
        stub = HTTP.serve!(router, "127.0.0.1", 0; verbose=false)
        try
            port = ModelContextProtocol.bound_http_port(stub)
            transport = ModelContextProtocol.MCPTransportDescriptor(kind=:http, url="http://127.0.0.1:$(port)/mcp")
            discovery = ModelContextProtocol.MCPDiscovery(manifest=Dict{String,Any}(), transports=[transport], default_transport=transport)
            client = prepare_manual_client(discovery)
            initialize_client!(client)
            streamed_notes = String[]
            register_notification_handler!(client, "notifications/message", (__, _, params) -> begin
                push!(streamed_notes, String(get(params, "data", "")))
                nothing
            end)
            tools = list_tools(client)
            @test [t["name"] for t in tools["tools"]] == ["streamed"]
            @test streamed_notes == ["stream-note"]
        finally
            close(stub)
        end
    end

    @testset "event listener on a stream the server keeps open" begin
        release = Channel{Nothing}(1)
        stub = HTTP.serve!("127.0.0.1", 0; verbose=false) do req
            if req.method == "GET"
                notification = JSON.json(Dict("jsonrpc" => "2.0", "method" => "notifications/tools/list_changed"))
                return ModelContextProtocol.build_sse_response(HTTP.Headers()) do stream
                    write(stream, HTTP.SSEEvent(notification; id="1"))
                    take!(release)
                end
            end
            payload = JSON.parse(String(req.body))
            id = get(payload, "id", nothing)
            id === nothing && return HTTP.Response(202)
            result = Dict("protocolVersion" => "2025-11-25", "capabilities" => Dict(),
                "serverInfo" => Dict("name" => "Open stream", "version" => "0.1.0"))
            HTTP.Response(200, ["Content-Type" => "application/json", "MCP-Session-Id" => "open-stream"],
                JSON.json(Dict("jsonrpc" => "2.0", "id" => id, "result" => result)))
        end
        try
            port = ModelContextProtocol.bound_http_port(stub)
            transport = ModelContextProtocol.MCPTransportDescriptor(kind=:http, url="http://127.0.0.1:$(port)/mcp")
            discovery = ModelContextProtocol.MCPDiscovery(manifest=Dict{String,Any}(), transports=[transport], default_transport=transport)
            client = prepare_manual_client(discovery)
            initialize_client!(client)
            changes = Ref(0)
            register_notification_handler!(client, "notifications/tools/list_changed", (_c, _m, _p) -> (changes[] += 1))
            start_event_listener!(client)
            @test timedwait(() -> changes[] == 1, 10.0; pollint=0.05) == :ok
            @test client.last_event_id == "1"
            stop_event_listener!(client)
        finally
            put!(release, nothing)
            close(stub)
        end
    end
end

function modern_http_request(method::String; id="1", params=Dict{String,Any}(), version=ModelContextProtocol.PROTOCOL_VERSION_2026_07_28, mcp_method=method, mcp_name=nothing, header_version=version, include_meta=true, extra_headers=Pair{String,String}[])
    body_params = Dict{String,Any}(params)
    if include_meta
        meta = get(body_params, "_meta", Dict{String,Any}())
        meta = Dict{String,Any}(meta)
        get!(meta, ModelContextProtocol.META_PROTOCOL_VERSION, version)
        get!(meta, ModelContextProtocol.META_CLIENT_CAPABILITIES, Dict{String,Any}())
        body_params["_meta"] = meta
    end
    headers = [
        "Content-Type" => "application/json",
        "Accept" => "application/json, text/event-stream",
    ]
    header_version !== nothing && push!(headers, "MCP-Protocol-Version" => header_version)
    mcp_method !== nothing && push!(headers, "Mcp-Method" => mcp_method)
    mcp_name !== nothing && push!(headers, "Mcp-Name" => mcp_name)
    append!(headers, extra_headers)
    body = Dict{String,Any}("jsonrpc" => "2.0", "method" => method, "params" => body_params)
    id !== nothing && (body["id"] = id)
    return HTTP.Request("POST", "/v1/mcp", headers, codeunits(JSON.json(body)))
end

@testset "MCP 2026-07-28" begin
    @testset "stateless server requests" begin
        server = MCPServer(name="Modern Server", version="1.2.3", instructions="Use the echo tool.")
        register_tool!(
            server;
            name="echo",
            handler=(::MCPRequestContext, args::Dict{String,Any}) -> Dict(
                "content" => [Dict("type" => "text", "text" => String(get(args, "message", "")))],
            ),
        )
        register_resource!(
            server;
            uri="memory://doc",
            handler=(::MCPRequestContext, ::Dict{String,Any}) -> Dict("contents" => Any[]),
        )
        respond(req) = ModelContextProtocol.handle_jsonrpc_request(server, req)

        discover = respond(modern_http_request("server/discover"))
        @test discover.status == 200
        discover_payload = JSON.parse(String(discover.body))["result"]
        @test discover_payload["resultType"] == "complete"
        @test ModelContextProtocol.PROTOCOL_VERSION_2026_07_28 in discover_payload["supportedVersions"]
        @test ModelContextProtocol.DEFAULT_PROTOCOL_VERSION in discover_payload["supportedVersions"]
        @test discover_payload["_meta"][ModelContextProtocol.META_SERVER_INFO]["name"] == "Modern Server"
        @test discover_payload["instructions"] == "Use the echo tool."
        @test discover_payload["ttlMs"] == 60_000

        listed = respond(modern_http_request("tools/list"))
        @test listed.status == 200
        listed_payload = JSON.parse(String(listed.body))["result"]
        @test listed_payload["resultType"] == "complete"
        @test listed_payload["ttlMs"] == 60_000
        @test listed_payload["cacheScope"] == "private"
        @test listed_payload["_meta"][ModelContextProtocol.META_SERVER_INFO]["version"] == "1.2.3"
        @test only(listed_payload["tools"])["name"] == "echo"

        missing_meta = respond(modern_http_request("tools/list"; include_meta=false))
        @test missing_meta.status == 400
        @test JSON.parse(String(missing_meta.body))["error"]["code"] == -32602

        missing_capabilities = respond(modern_http_request(
            "tools/list";
            params=Dict{String,Any}(
                "_meta" => Dict(
                    ModelContextProtocol.META_PROTOCOL_VERSION => ModelContextProtocol.PROTOCOL_VERSION_2026_07_28,
                ),
            ),
            include_meta=false,
        ))
        @test missing_capabilities.status == 400
        @test JSON.parse(String(missing_capabilities.body))["error"]["code"] == -32602

        called = respond(modern_http_request(
            "tools/call";
            params=Dict{String,Any}("name" => "echo", "arguments" => Dict("message" => "hi")),
            mcp_name="echo",
        ))
        @test called.status == 200
        called_payload = JSON.parse(String(called.body))["result"]
        @test called_payload["resultType"] == "complete"
        @test called_payload["content"][1]["text"] == "hi"

        protected_called = Ref(false)
        register_tool!(
            server;
            name="sampling-tool",
            required_client_capabilities=Dict(
                "sampling" => Dict("tools" => Dict("enabled" => true)),
            ),
            handler=(::MCPRequestContext, ::Dict{String,Any}) -> begin
                protected_called[] = true
                Dict("content" => [Dict("type" => "text", "text" => "sampled")])
            end,
        )
        rejected_capability = respond(modern_http_request(
            "tools/call";
            params=Dict{String,Any}("name" => "sampling-tool"),
            mcp_name="sampling-tool",
        ))
        @test rejected_capability.status == 400
        rejected_payload = JSON.parse(String(rejected_capability.body))
        @test rejected_payload["error"]["code"] == -32021
        @test haskey(rejected_payload["error"]["data"]["requiredCapabilities"], "sampling")
        @test !protected_called[]

        accepted_capability = respond(modern_http_request(
            "tools/call";
            params=Dict{String,Any}(
                "name" => "sampling-tool",
                "_meta" => Dict(
                    ModelContextProtocol.META_CLIENT_CAPABILITIES => Dict(
                        "sampling" => Dict("tools" => Dict("enabled" => true)),
                    ),
                ),
            ),
            mcp_name="sampling-tool",
        ))
        @test accepted_capability.status == 200
        @test protected_called[]

        missing_method_header = respond(modern_http_request("tools/list"; mcp_method=nothing))
        @test missing_method_header.status == 400
        @test JSON.parse(String(missing_method_header.body))["error"]["code"] == -32020

        name_mismatch = respond(modern_http_request(
            "tools/call";
            params=Dict{String,Any}("name" => "echo"),
            mcp_name="other",
        ))
        @test name_mismatch.status == 400
        @test JSON.parse(String(name_mismatch.body))["error"]["code"] == -32020

        version_mismatch = respond(modern_http_request("tools/list"; header_version="2025-11-25"))
        @test version_mismatch.status == 400
        @test JSON.parse(String(version_mismatch.body))["error"]["code"] == -32020

        unsupported = respond(modern_http_request("tools/list"; version="1900-01-01"))
        @test unsupported.status == 400
        unsupported_error = JSON.parse(String(unsupported.body))["error"]
        @test unsupported_error["code"] == -32022
        @test ModelContextProtocol.PROTOCOL_VERSION_2026_07_28 in unsupported_error["data"]["supported"]
        @test unsupported_error["data"]["requested"] == "1900-01-01"

        removed = respond(modern_http_request("ping"))
        @test removed.status == 404
        @test JSON.parse(String(removed.body))["error"]["code"] == -32601

        not_found = respond(modern_http_request(
            "resources/read";
            params=Dict{String,Any}("uri" => "memory://missing"),
            mcp_name="memory://missing",
        ))
        @test JSON.parse(String(not_found.body))["error"]["code"] == -32602

        encoded_name = string("=?base64?", ModelContextProtocol.base64encode("echo"), "?=")
        encoded = respond(modern_http_request(
            "tools/call";
            params=Dict{String,Any}("name" => "echo", "arguments" => Dict("message" => "enc")),
            mcp_name=encoded_name,
        ))
        @test encoded.status == 200
        @test_throws ArgumentError MCPServer(MCPServerConfig(name="bad-cache", version="1", cache_ttl_ms=-1))
        @test_throws ArgumentError MCPServer(MCPServerConfig(name="bad-cache", version="1", cache_scope="shared"))
    end

    @testset "custom tool headers" begin
        schema = Dict{String,Any}(
            "type" => "object",
            "properties" => Dict{String,Any}(
                "region" => Dict("type" => "string", "x-mcp-header" => "Region"),
                "priority" => Dict("type" => "integer", "x-mcp-header" => "Priority"),
                "nested" => Dict(
                    "type" => "object",
                    "properties" => Dict(
                        "enabled" => Dict("type" => "boolean", "x-mcp-header" => "Enabled"),
                    ),
                ),
            ),
        )
        specs = ModelContextProtocol.mcp_header_specs(schema)
        @test Set((s.name, Tuple(s.path), s.type) for s in specs) == Set([
            ("Enabled", ("nested", "enabled"), "boolean"),
            ("Priority", ("priority",), "integer"),
            ("Region", ("region",), "string"),
        ])

        invalid_schemas = [
            Dict("type" => "object", "properties" => Dict("x" => Dict("type" => "string", "x-mcp-header" => ""))),
            Dict("type" => "object", "properties" => Dict("x" => Dict("type" => "number", "x-mcp-header" => "X"))),
            Dict("type" => "object", "properties" => Dict(
                "x" => Dict("type" => "string", "x-mcp-header" => "Same"),
                "y" => Dict("type" => "string", "x-mcp-header" => "same"),
            )),
            Dict("type" => "object", "oneOf" => [Dict(
                "properties" => Dict("x" => Dict("type" => "string", "x-mcp-header" => "X")),
            )]),
        ]
        for invalid in invalid_schemas
            @test_throws ArgumentError ModelContextProtocol.mcp_header_specs(invalid)
        end
        @test ModelContextProtocol.encode_mcp_name("us west 1") == "us west 1"
        @test ModelContextProtocol.decode_mcp_name("=?base64?SGVsbG8=?=") == "Hello"
        @test ModelContextProtocol.decode_mcp_name("=?base64?SGVsbG8?=") === nothing
        @test ModelContextProtocol.encode_mcp_header_value(false, "boolean") == "false"
        @test ModelContextProtocol.encode_mcp_header_value(9_007_199_254_740_991, "integer") == "9007199254740991"
        @test_throws ArgumentError ModelContextProtocol.encode_mcp_header_value(big(9_007_199_254_740_992), "integer")

        server = MCPServer(name="Header Server", version="0.1.0")
        register_tool!(
            server;
            name="routed",
            input_schema=schema,
            handler=(::MCPRequestContext, args::Dict{String,Any}) -> Dict(
                "structuredContent" => [args["region"], args["priority"]],
            ),
        )
        valid = ModelContextProtocol.handle_jsonrpc_request(server, modern_http_request(
            "tools/call";
            params=Dict{String,Any}(
                "name" => "routed",
                "arguments" => Dict(
                    "region" => "us west 1",
                    "priority" => 4,
                    "nested" => Dict("enabled" => true),
                ),
            ),
            mcp_name="routed",
            extra_headers=[
                "Mcp-Param-Region" => "us west 1",
                "Mcp-Param-Priority" => "4",
                "Mcp-Param-Enabled" => "true",
            ],
        ))
        @test valid.status == 200
        @test JSON.parse(String(valid.body))["result"]["structuredContent"] == Any["us west 1", 4]

        missing = ModelContextProtocol.handle_jsonrpc_request(server, modern_http_request(
            "tools/call";
            params=Dict{String,Any}("name" => "routed", "arguments" => Dict("region" => "west")),
            mcp_name="routed",
        ))
        @test missing.status == 400
        @test JSON.parse(String(missing.body))["error"]["code"] == -32020

        mismatch = ModelContextProtocol.handle_jsonrpc_request(server, modern_http_request(
            "tools/call";
            params=Dict{String,Any}("name" => "routed", "arguments" => Dict("region" => "west")),
            mcp_name="routed",
            extra_headers=["Mcp-Param-Region" => "east"],
        ))
        @test mismatch.status == 400
        @test JSON.parse(String(mismatch.body))["error"]["code"] == -32020
    end

    @testset "custom header client filtering" begin
        received_headers = Dict{String,String}[]
        router = HTTP.Router()
        HTTP.register!(router, "POST", "/mcp", req -> begin
            payload = JSON.parse(String(req.body))
            method = payload["method"]
            id = payload["id"]
            result = if method == "tools/list"
                Dict(
                    "resultType" => "complete",
                    "tools" => [
                        Dict(
                            "name" => "valid",
                            "inputSchema" => Dict(
                                "type" => "object",
                                "properties" => Dict(
                                    "region" => Dict("type" => "string", "x-mcp-header" => "Region"),
                                ),
                            ),
                        ),
                        Dict(
                            "name" => "invalid",
                            "inputSchema" => Dict(
                                "type" => "object",
                                "properties" => Dict(
                                    "value" => Dict("type" => "string", "x-mcp-header" => ""),
                                ),
                            ),
                        ),
                    ],
                )
            else
                push!(received_headers, Dict{String,String}(String(k) => String(v) for (k, v) in req.headers))
                Dict("content" => [Dict("type" => "text", "text" => "ok")])
            end
            HTTP.Response(
                200,
                ["Content-Type" => "application/json"],
                JSON.json(Dict("jsonrpc" => "2.0", "id" => id, "result" => result)),
            )
        end)
        stub = HTTP.serve!(router, "127.0.0.1", 0; verbose=false)
        try
            port = ModelContextProtocol.bound_http_port(stub)
            transport = MCPTransportDescriptor(kind=:http, url="http://127.0.0.1:$(port)/mcp")
            discovery = MCPDiscovery(
                manifest=Dict{String,Any}(),
                transports=[transport],
                default_transport=transport,
            )
            client = prepare_manual_client(
                discovery;
                config=MCPClientConfig(protocol_version=ModelContextProtocol.PROTOCOL_VERSION_2026_07_28),
            )
            listed = @test_logs (:warn, r"Ignoring tool with invalid x-mcp-header") list_tools(client)
            @test [tool["name"] for tool in listed["tools"]] == ["valid"]
            result = call_tool(client, "valid"; arguments=Dict("region" => "us-west1"))
            @test result["content"][1]["text"] == "ok"
            @test received_headers[end]["Mcp-Param-Region"] == "us-west1"
        finally
            close(stub)
        end
    end

    @testset "MRTR input_required round trip" begin
        server = MCPServer(name="MRTR Server", version="0.1.0")
        register_tool!(
            server;
            name="confirm-op",
            handler=(context::MCPRequestContext, args::Dict{String,Any}) -> begin
                responses = ModelContextProtocol.input_responses(context)
                if responses === nothing
                    return MCPInputRequired(
                        input_requests=Dict{String,Any}(
                            "approval" => Dict{String,Any}(
                                "method" => "elicitation/create",
                                "params" => Dict{String,Any}("mode" => "form", "message" => "Confirm?"),
                            ),
                            "sample" => Dict{String,Any}(
                                "method" => "sampling/createMessage",
                                "params" => Dict{String,Any}(),
                            ),
                        ),
                        request_state="state-token",
                    )
                end
                state = ModelContextProtocol.request_state(context)
                return Dict(
                    "content" => [Dict("type" => "text", "text" => "approved:$(state)")],
                )
            end,
        )
        respond(req) = JSON.parse(String(ModelContextProtocol.handle_jsonrpc_request(server, req).body))

        first_attempt = respond(modern_http_request(
            "tools/call";
            params=Dict{String,Any}(
                "name" => "confirm-op",
                "_meta" => Dict{String,Any}(
                    ModelContextProtocol.META_CLIENT_CAPABILITIES => Dict("elicitation" => Dict()),
                ),
            ),
            mcp_name="confirm-op",
        ))["result"]
        @test first_attempt["resultType"] == "input_required"
        @test haskey(first_attempt["inputRequests"], "approval")
        @test !haskey(first_attempt["inputRequests"], "sample")
        @test first_attempt["requestState"] == "state-token"

        retry = respond(modern_http_request(
            "tools/call";
            id="2",
            params=Dict{String,Any}(
                "name" => "confirm-op",
                "inputResponses" => Dict{String,Any}("approval" => Dict{String,Any}("action" => "accept")),
                "requestState" => "state-token",
                "_meta" => Dict{String,Any}(
                    ModelContextProtocol.META_CLIENT_CAPABILITIES => Dict("elicitation" => Dict()),
                ),
            ),
            mcp_name="confirm-op",
        ))["result"]
        @test retry["resultType"] == "complete"
        @test retry["content"][1]["text"] == "approved:state-token"

        register_prompt!(
            server;
            name="context-prompt",
            handler=(context::MCPRequestContext, ::Dict{String,Any}) -> begin
                ModelContextProtocol.input_responses(context) === nothing && return MCPInputRequired(
                    input_requests=Dict(
                        "context" => Dict(
                            "method" => "elicitation/create",
                            "params" => Dict("message" => "Context?"),
                        ),
                    ),
                )
                Dict("messages" => Any[])
            end,
        )
        prompt_first = respond(modern_http_request(
            "prompts/get";
            params=Dict{String,Any}(
                "name" => "context-prompt",
                "_meta" => Dict{String,Any}(
                    ModelContextProtocol.META_CLIENT_CAPABILITIES => Dict("elicitation" => Dict()),
                ),
            ),
            mcp_name="context-prompt",
        ))["result"]
        @test prompt_first["resultType"] == "input_required"
        @test haskey(prompt_first["inputRequests"], "context")
    end

    @testset "modern client end to end" begin
        state, http_server = start_mcp_test_server()
        base = base_url(http_server)
        register_tool!(
            http_server.server;
            name="noisy",
            handler=(context::MCPRequestContext, ::Dict{String,Any}) -> begin
                ModelContextProtocol.send_progress!(context; progress=1, total=2, message="halfway")
                ModelContextProtocol.send_log!(context, "info", "working")
                Dict("content" => [Dict("type" => "text", "text" => "done")])
            end,
        )
        register_tool!(
            http_server.server;
            name="routed",
            input_schema=Dict(
                "type" => "object",
                "properties" => Dict(
                    "region" => Dict("type" => "string", "x-mcp-header" => "Region"),
                    "priority" => Dict("type" => "integer", "x-mcp-header" => "Priority"),
                ),
            ),
            handler=(::MCPRequestContext, ::Dict{String,Any}) -> Dict(
                "content" => [Dict("type" => "text", "text" => "routed")],
            ),
        )
        try
            discovery = discover_server(base)
            client = prepare_manual_client(
                discovery;
                config=MCPClientConfig(protocol_version=ModelContextProtocol.PROTOCOL_VERSION_2026_07_28),
            )
            info = initialize_client!(client)
            @test ModelContextProtocol.PROTOCOL_VERSION_2026_07_28 in info["supportedVersions"]
            @test info["_meta"][ModelContextProtocol.META_SERVER_INFO]["name"] == "Stub MCP Server"

            tools = list_tools(client)
            @test tools["resultType"] == "complete"
            @test tools["ttlMs"] == 60_000
            @test "echo" in [t["name"] for t in tools["tools"]]

            echo = call_tool(client, "echo"; arguments=Dict("message" => "modern hello"))
            @test !ModelContextProtocol.is_input_required(echo)
            @test echo["content"][1]["text"] == "modern hello"
            @test any(h -> get(h, "Mcp-Method", "") == "tools/call", state.headers)
            @test any(h -> get(h, "Mcp-Name", "") == "echo", state.headers)

            routed = call_tool(
                client,
                "routed";
                arguments=Dict("region" => "us west 1", "priority" => 42),
            )
            @test routed["content"][1]["text"] == "routed"
            @test get(state.headers[end], "Mcp-Param-Region", nothing) == "us west 1"
            @test get(state.headers[end], "Mcp-Param-Priority", nothing) == "42"
            @test ModelContextProtocol.default_client_info()["version"] == string(pkgversion(ModelContextProtocol))
            @test_throws MCPError ping(client)
            @test_throws MCPError cancel_request(client, "request-1")
            @test_throws MCPError open_event_stream(client)

            progress_events = Dict{String,Any}[]
            log_events = Dict{String,Any}[]
            register_notification_handler!(client, "notifications/progress", (__, _, params) -> begin
                push!(progress_events, ModelContextProtocol.to_json_dict(params))
                nothing
            end)
            register_notification_handler!(client, "notifications/message", (__, _, params) -> begin
                push!(log_events, ModelContextProtocol.to_json_dict(params))
                nothing
            end)
            noisy = call_tool(
                client,
                "noisy";
                meta=Dict(
                    "progressToken" => "tok-1",
                    ModelContextProtocol.META_LOG_LEVEL => "info",
                ),
            )
            @test noisy["content"][1]["text"] == "done"
            @test length(progress_events) == 1
            @test progress_events[1]["progressToken"] == "tok-1"
            @test progress_events[1]["message"] == "halfway"
            @test length(log_events) == 1
            @test log_events[1]["data"] == "working"

            # without opt-in _meta, notifications are suppressed and the response is plain JSON
            quiet = call_tool(client, "noisy")
            @test quiet["content"][1]["text"] == "done"
            @test length(progress_events) == 1
            @test length(log_events) == 1

            acks = Dict{String,Any}[]
            list_changes = String[]
            register_notification_handler!(client, "notifications/subscriptions/acknowledged", (__, _, params) -> begin
                push!(acks, ModelContextProtocol.to_json_dict(params))
                nothing
            end)
            register_notification_handler!(client, "notifications/tools/list_changed", (__, _, __) -> begin
                push!(list_changes, "tools")
                nothing
            end)
            listen = ModelContextProtocol.listen_subscriptions!(client; tools_list_changed=true)
            # HTTP.jl 2.x's server currently buffers SSE response bodies until the
            # stream closes (its own `sse_stream` do-block example exhibits this),
            # so mid-stream events only reach the client on graceful closure there.
            # HTTP.jl 1.x streams events live.
            http_streams_live = pkgversion(HTTP) < v"2"
            if http_streams_live
                @test timedwait(() -> !isempty(acks), 5.0; pollint=0.05) == :ok
            else
                # wait for the listen request to register server-side before notifying
                @test timedwait(() -> !isempty(http_server.server.listeners), 10.0; pollint=0.05) == :ok
            end

            register_tool!(
                http_server.server;
                name="late-arrival",
                handler=(::MCPRequestContext, ::Dict{String,Any}) -> Dict("content" => Any[]),
            )
            http_streams_live && @test timedwait(() -> !isempty(list_changes), 5.0; pollint=0.05) == :ok

            ModelContextProtocol.close_subscription_listeners!(http_server.server)
            @test timedwait(() -> istaskdone(listen.task), 5.0; pollint=0.05) == :ok
            # graceful closure delivers all opted-in events under both transports
            @test timedwait(() -> !isempty(acks) && !isempty(list_changes), 5.0; pollint=0.05) == :ok
            @test acks[1]["notifications"]["toolsListChanged"] == true
            @test acks[1]["_meta"][ModelContextProtocol.META_SUBSCRIPTION_ID] == listen.id
        finally
            stop_mcp_test_server(http_server)
        end
    end
end
include("stdio.jl")
include("trim_compile_tests.jl")
