import AgentsCore

extension ComponentDeclaration {
  package var name: String? {
    switch self {
    case .skills, .instructions: nil
    case .plugin(.host(let value)): value.name
    case .plugin(.components(let value)): value.name
    case .mcpServer(let name, _, _, _, _, _), .hook(let name, _, _, _, _, _, _, _),
      .subagent(let name, _, _, _, _, _, _, _), .command(let name, _, _, _, _, _, _),
      .lspServer(let name, _, _, _, _, _, _), .permissions(let name, _, _, _, _),
      .ignore(let name, _, _, _, _, _):
      name
    }
  }

  var agents: [AgentID]? {
    switch self {
    case .plugin(.host(let value)): value.agents
    case .plugin(.components(let value)): value.agents
    case .skills(_, let value): value.agents
    case .instructions(let value): value.agents
    case .mcpServer(_, _, let agents, _, _, _), .hook(_, _, _, _, _, let agents, _, _),
      .subagent(_, _, _, _, _, let agents, _, _), .command(_, _, _, _, let agents, _, _),
      .lspServer(_, _, _, _, let agents, _, _), .permissions(_, _, let agents, _, _),
      .ignore(_, _, _, let agents, _, _):
      agents
    }
  }

  package var condition: DeclarationCondition? {
    switch self {
    case .plugin(.host(let value)): value.condition
    case .plugin(.components(let value)): value.condition
    case .skills(_, let value): value.condition
    case .instructions(let value): value.condition
    case .mcpServer(_, _, _, let condition, _, _), .hook(_, _, _, _, _, _, let condition, _),
      .subagent(_, _, _, _, _, _, let condition, _), .command(_, _, _, _, _, let condition, _),
      .lspServer(_, _, _, _, _, let condition, _), .permissions(_, _, _, let condition, _),
      .ignore(_, _, _, _, let condition, _):
      condition
    }
  }

  package var resources: [ResourceDeclaration] {
    func run(_ value: ExecutableDeclaration) -> [ResourceDeclaration] {
      let executable =
        value.executable.contains("/")
        ? [ResourceDeclaration(path: value.executable, source: value.executableSource)] : []
      return executable + (value.workingDirectory.map { [$0] } ?? [])
    }
    func prompt(_ value: PromptBody) -> [ResourceDeclaration] {
      if case .file(let resource) = value { return [resource] }
      return []
    }
    switch self {
    case .mcpServer(_, .stdio(let value), _, _, _, _): return run(value)
    case .hook(_, _, let value, _, _, _, _, _), .lspServer(_, let value, _, _, _, _, _):
      return run(value)
    case .subagent(_, _, let value, _, _, _, _, _), .command(_, _, let value, _, _, _, _):
      return prompt(value)
    case .plugin(.components(let spec)):
      return [ResourceDeclaration(path: spec.path, source: spec.source)]
    case .plugin(.host(let spec)):
      guard case .bundle(let source, let path) = spec.selector else { return [] }
      return [ResourceDeclaration(path: path, source: source)]
    default: return []
    }
  }

  /// Content comparison uses resolved resource evidence and effective targets separately.
  var comparisonPayload: ComponentDeclaration {
    func run(_ value: ExecutableDeclaration) -> ExecutableDeclaration {
      var result = value
      result.executableSource = nil
      if let path = value.workingDirectory {
        result.workingDirectory = ResourceDeclaration(path: path.path)
      }
      return result
    }
    func body(_ value: PromptBody) -> PromptBody {
      if case .file(let path) = value { return .file(ResourceDeclaration(path: path.path)) }
      return value
    }
    switch self {
    case .mcpServer(let name, let transport, _, _, let native, let registry):
      let resolved: MCPTransportDeclaration
      if case .stdio(let value) = transport {
        resolved = .stdio(run(value))
      } else {
        resolved = transport
      }
      return .mcpServer(name: name, transport: resolved, native: native, registry: registry)
    case .hook(let name, let event, let invocation, let matcher, let timeout, _, _, let native):
      return .hook(
        name: name, event: event, run: run(invocation), matcher: matcher, timeoutSeconds: timeout,
        native: native)
    case .subagent(let name, let description, let prompt, let model, let tools, _, _, let native):
      return .subagent(
        name: name, description: description, prompt: body(prompt), model: model, tools: tools,
        native: native)
    case .command(let name, let description, let prompt, let parameters, _, _, let native):
      return .command(
        name: name, description: description, prompt: body(prompt), parameters: parameters,
        native: native
      )
    case .lspServer(let name, let invocation, let languages, let options, _, _, let native):
      return .lspServer(
        name: name, run: run(invocation), languages: languages, initializationOptions: options,
        native: native)
    case .permissions(let name, let rules, _, _, let native):
      return .permissions(name: name, rules: rules, native: native)
    case .ignore(let name, let patterns, let purpose, _, _, let native):
      return .ignore(name: name, patterns: patterns, purpose: purpose, native: native)
    case .plugin(.host(var spec)):
      spec.agents = []
      spec.condition = nil
      return .plugin(.host(spec))
    case .plugin(.components(var spec)):
      spec.source = "."
      spec.agents = nil
      spec.condition = nil
      return .plugin(.components(spec))
    case .skills, .instructions: return self
    }
  }
}
