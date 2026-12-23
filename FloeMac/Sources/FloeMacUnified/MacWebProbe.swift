// SPDX-License-Identifier: MPL-2.0
#if FLOE_MAC_HOST_SMOKE
import Foundation

/// All requests use the bound loopback port. Never emit request data, URLs or server responses.
@MainActor final class MacWebProbe {
    private let client: URLSession
    private var address = ""
    private var bearer = ""
    private(set) var checks: [String: Bool] = [:]
    private var stage = "start"

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 8
        client = URLSession(configuration: cfg)
    }

    private func call(_ path: String, _ fields: [String: String]? = nil, status: Int = 200,
                      origin: String? = nil, mime: String = "application/json") async throws -> Data {
        guard let url = URL(string: address + path), url.host == "127.0.0.1" else { throw MacWebError.bad }
        var request = URLRequest(url: url)
        if let fields {
            request.httpMethod = "POST"
            request.httpBody = try JSONEncoder().encode(fields)
            request.setValue(mime, forHTTPHeaderField: "Content-Type")
        }
        if !bearer.isEmpty { request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization") }
        request.setValue(origin ?? address, forHTTPHeaderField: "Origin")
        let (bytes, response) = try await client.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == status,
              http.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == nil,
              http.value(forHTTPHeaderField: "Cache-Control") == "no-store",
              http.value(forHTTPHeaderField: "Content-Security-Policy") != nil else { throw MacWebError.bad }
        return bytes
    }

    private func paired(_ web: MacWebUI, _ source: any MacWebTaskSource, _ assets: URL?,
                        stale: String? = nil) async throws -> String {
        web.enable(source, resources: assets)
        for _ in 0..<100 where web.port == nil { try await Task.sleep(for: .milliseconds(25)) }
        guard let port = web.port, let code = try web.openingURL().fragment else { throw MacWebError.bad }
        address = "http://127.0.0.1:\(port)"
        _ = try await call("/api/state", status: 401)
        bearer = ""
        if let stale { _ = try await call("/api/pair", ["ticket":stale], status: 401) }
        _ = try await call("/api/pair", ["ticket":code], status: 403, origin: "http://localhost:\(port)")
        _ = try await call("/api/pair", ["ticket":code], status: 415, mime: "text/plain")
        let reply = try await call("/api/pair", ["ticket":code])
        guard let key = try JSONDecoder().decode([String:String].self, from: reply)["token"], key.count >= 40 else {
            throw MacWebError.unauthorized
        }
        bearer = key
        _ = try await call("/api/pair", ["ticket":code], status: 401)
        return code
    }

    private struct State: Decodable {
        struct Item: Decodable { let id: String }
        let projects: [Item]
        let tasks: [Item]
    }
    private struct TaskInfo: Decodable { let id, status: String; let canStop: Bool }
    private func state() async throws -> State {
        try JSONDecoder().decode(State.self, from: await call("/api/state"))
    }

    func run(_ web: MacWebUI, _ source: any MacWebTaskSource, project: MacWebProject,
             assets: URL? = Bundle.main.resourceURL,
             afterClose: @MainActor () async -> Bool) async -> [String: Bool] {
        defer { web.disable(); client.invalidateAndCancel(); bearer = "" }
        do {
            guard !web.enabled, web.port == nil else { throw MacWebError.bad }
            checks["defaultOff"] = true
            stage = "pair"
            _ = try await paired(web, source, assets)
            checks["pair"] = true
            stage = "assets"
            guard let assets else { throw MacWebError.missing }
            for name in ["index.html","app.js","brand.png","app.css"] {
                let body = try await call("/" + name)
                guard body == (try Data(contentsOf: assets.appendingPathComponent(name))) else { throw MacWebError.bad }
            }
            _ = try await call("/%2e%2e/secret", status: 404)
            _ = try await call("/api/state", status: 403, origin: "null")
            checks["assets"] = true
            stage = "scope"
            let initial = try await state()
            guard initial.projects.isEmpty, initial.tasks.isEmpty else { throw MacWebError.bad }
            let op = UUID().uuidString
            var body = ["projectID":project.id.uuidString,"operationID":op,"text":"Create web-check.txt"]
            _ = try await call("/api/tasks", body, status: 403)
            web.setAllowed(project, true, files: true)
            guard let grant = try await state().projects.first, grant.id != project.id.uuidString else { throw MacWebError.bad }
            body["projectID"] = grant.id
            checks["scope"] = true
            stage = "task"
            let task = try JSONDecoder().decode(TaskInfo.self, from: await call("/api/tasks",body))
            let path = "/api/tasks/" + task.id
            let replay = try JSONDecoder().decode(TaskInfo.self, from: await call("/api/tasks",body))
            guard replay.id == task.id, try await state().tasks.count == 1 else { throw MacWebError.conflict }
            var changed = body
            changed["text"] = "another operation"
            _ = try await call("/api/tasks", changed, status: 409)
            _ = try await call("/api/tasks/" + UUID().uuidString, status: 404)
            _ = try await call(path + "/approve", ["operationID":UUID().uuidString], status: 404)
            checks["task"] = true
            stage = "desktopApproval"
            var seen = false
            for _ in 0..<60 {
                let current = try JSONDecoder().decode(TaskInfo.self, from: await call(path))
                if current.status == "waiting", current.canStop { seen = true; break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard seen else { throw MacWebError.unavailable }
            checks["desktopApproval"] = true
            stage = "revoke"
            web.setAllowed(project,false)
            _ = try await call(path, status: 404)
            _ = try await call(path + "/stop", ["operationID": UUID().uuidString], status: 404)
            guard try await state().tasks.isEmpty else { throw MacWebError.conflict }
            checks["revoke"] = true
            stage = "shutdown"
            let unused = try web.openingURL().fragment
            web.disable()
            guard !web.enabled, web.port == nil, await afterClose() else { throw MacWebError.conflict }
            try await Task.sleep(for: .milliseconds(100))
            do { _ = try await call("/api/state"); throw MacWebError.bad }
            catch is URLError { checks["shutdown"] = true }
            stage = "restart"
            _ = try await paired(web,source,assets,stale:unused)
            let reopened = try await state()
            guard reopened.projects.isEmpty, reopened.tasks.isEmpty else { throw MacWebError.conflict }
            checks["restart"] = true
            stage = "stop"
            web.setAllowed(project,true,files:true)
            guard let fresh = try await state().projects.first, fresh.id != grant.id else { throw MacWebError.conflict }
            body["projectID"] = fresh.id
            _ = try await call("/api/tasks",body,status:409)
            body["operationID"] = UUID().uuidString
            checks["restartReplay"] = true
            stage = "secondCreate"
            let second = try JSONDecoder().decode(TaskInfo.self, from: await call("/api/tasks",body))
            let secondPath = "/api/tasks/" + second.id
            let stopID = ["operationID":UUID().uuidString]
            checks[stage] = true
            stage = "stopRequest"
            let stopped = try JSONDecoder().decode(TaskInfo.self, from: await call(secondPath + "/stop",stopID))
            checks[stage] = true
            stage = "stop"
            guard !stopped.canStop, second.id != task.id else { throw MacWebError.conflict }
            for _ in 0..<60 {
                let item = try JSONDecoder().decode(TaskInfo.self, from: await call(secondPath))
                if ["cancelled","interrupted"].contains(item.status) { checks["stop"] = true; break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard checks["stop"] == true else { throw MacWebError.conflict }
            stage = "stopReplay"
            _ = try await call(secondPath + "/stop", stopID)
            checks["stopReplay"] = true
        } catch { checks[stage] = false }
        return checks
    }
}
#endif
