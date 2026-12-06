import AppKit
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost

/// What a pass measures on a host that answers: its disk is printed in steps of 100 MB, its latency in steps of 5 ms.
private func health(of host: RemoteHostInfo, cpu: Int, memory: Int, latency: Int? = nil) -> RemoteHostHealth {
    HostHealthEvaluator.makeHealth(
        host: host, cpuUsagePercent: cpu, memoryUsagePercent: memory, diskAvailableBytes: 55_123_456_789,
        diskTotalBytes: 105_000_000_000, latencyMilliseconds: latency)
}

/// `list-hosts --json`: each host's health and sessions as one JSON document, beside the list.
@MainActor
final class ListHostsJSONTests: XCTestCase {
    private var root: URL!
    private var model: AppModel!

    private let build = RemoteHostInfo(id: "build-host", displayName: "Build", sshTarget: "ci@build-host.example")
    private let down = RemoteHostInfo(id: "down-host", displayName: "Down")
    private let spare = RemoteHostInfo(id: "spare-host", displayName: "Spare")
    /// The start of a pass, and that time as the document prints it.
    private let pass = Date(timeIntervalSince1970: 1_796_504_531)
    private let passAt = "2026-12-05T21:02:11.000Z"
    private let load: (average: [Double]?, swapUsedBytes: UInt64?) = ([7.87, 6.44, 5.98], 18_446_811_914)

    override func setUp() async throws {
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func request(_ command: String, action: String? = nil) -> ControlRequest {
        var request = ControlRequest(command: command)
        request.action = action
        return request
    }

    /// The hosts of a document, in its order.
    private func hosts(in response: ControlResponse) throws -> [NSDictionary] {
        let text = try XCTUnwrap(response.text)
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(Array(document.keys), ["hosts"])
        return try XCTUnwrap(document["hosts"] as? [NSDictionary])
    }

    /// When each host of a document was measured.
    private func measuredAt(in response: ControlResponse) throws -> [String?] {
        try hosts(in: response).map { ($0["health"] as? NSDictionary)?["measuredAt"] as? String }
    }

    /// Sessions on this Mac with and without a park record, on a host that one names by its id and one by its ssh
    /// target, and on a host that is no longer in the list. `provider` gives the health of each pass; without one
    /// the model's own monitor measures the remote hosts with `probe`.
    private func startFleet(
        provider: (() -> [RemoteHostHealth])? = nil, probe: HostHealthMonitor.RemoteHostProbe? = nil
    ) throws {
        func session(_ id: String, host: String? = nil) -> Session {
            Session(id: id, title: id, cwd: root.path, hostId: host)
        }
        let repository = StateRepository(path: root.appendingPathComponent("state.json"))
        try repository.save(PersistedState(projects: [Project(id: "fleet", name: "Fleet", cwd: root.path, sessions: [
            session("one"), session("two"), session("three"), session("four", host: "build-host"),
            session("five", host: "build-host.example"), session("six", host: "retired-host"),
        ])], selectedProjectId: nil))
        let hosts = [.local, build, down, spare]
        model = AppModel(
            stateRepository: repository, isAppActive: { false },
            agentActivityDirectory: root, resumeMarkerDirectory: root, availableHostsProvider: { hosts },
            hostHealthProvider: provider, hostHealthMonitor: HostHealthMonitor(remoteProbe: probe),
            sessionCreationLedger: SessionCreationLedger(url: root.appendingPathComponent("ledger.json")))
        model.projects[0].sessions[1].parked = ParkedSession(state: .parked, sinceMilliseconds: 1)
        model.projects[0].sessions[2].parked = ParkedSession(state: .parking, sinceMilliseconds: 1)
    }

    func testTheDocumentHoldsEachHostsHealthAndSessionsAndLeavesOutWhatTheAppDoesNotKnow() throws {
        let (build, down) = (build, down)
        let launch = Date()
        try startFleet(provider: {
            [health(of: .local, cpu: 41, memory: 63), health(of: build, cpu: 12, memory: 38, latency: 47),
             HostHealthEvaluator.makeHealth(host: down, reachable: false)]
        })

        // What a provider gives when the model is made is dated then.
        let launched = try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(
            XCTUnwrap(measuredAt(in: model.listHostsJSON(load: load))[0]))
        XCTAssertTrue((launch.addingTimeInterval(-0.001)...Date().addingTimeInterval(0.001)).contains(launched))

        model.refreshHostHealth(now: pass)
        let response = model.listHostsJSON(load: load)
        func measured(_ numbers: [String: Any]) -> [String: Any] {
            numbers.merging([
                "measuredAt": passAt, "reachable": true, "level": "healthy",
                "diskAvailableBytes": 55_100_000_000, "diskTotalBytes": 105_000_000_000,
            ]) { $1 }
        }
        XCTAssertEqual(try hosts(in: response), [
            [
                "id": "local", "name": "This Mac", "local": true, "sessionCount": 3, "parkedSessionCount": 2,
                "health": measured(["cpuUsagePercent": 41, "memoryUsagePercent": 63]),
                "loadAverage": [7.87, 6.44, 5.98], "swapUsedBytes": 18_446_811_914,
            ],
            [
                "id": "build-host", "name": "Build", "local": false, "sessionCount": 2, "parkedSessionCount": 0,
                "health": measured(["cpuUsagePercent": 12, "memoryUsagePercent": 38, "latencyMilliseconds": 45]),
            ],
            // A host that did not answer has a measurement with no number in it.
            [
                "id": "down-host", "name": "Down", "local": false, "sessionCount": 0, "parkedSessionCount": 0,
                "health": ["measuredAt": passAt, "reachable": false, "level": "critical"] as [String: Any],
            ],
            // One the app has not measured has none.
            ["id": "spare-host", "name": "Spare", "local": false, "sessionCount": 0, "parkedSessionCount": 0],
        ] as [NSDictionary])

        // One line, keys in order.
        let text = try XCTUnwrap(response.text)
        XCTAssertFalse(text.contains("\n"))
        XCTAssertTrue(text.hasSuffix(
            #"{"id":"spare-host","local":false,"name":"Spare","parkedSessionCount":0,"sessionCount":0}]}"#), text)

        // A pass that measures the same again is a later measurement.
        model.refreshHostHealth(now: pass.addingTimeInterval(30))
        let later = "2026-12-05T21:02:41.000Z"
        XCTAssertEqual(try measuredAt(in: model.listHostsJSON(load: load)), [later, later, later, nil])
    }

    func testAHostsCountsAreOfTheSessionsListStatusPrintsItsIdFor() throws {
        try startFleet()

        let text = try XCTUnwrap(model.listStatusJSON().text)
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let sessions = try XCTUnwrap(document["sessions"] as? [[String: Any]])
        let hosts = try hosts(in: model.listHostsJSON(load: load))
        for host in hosts {
            let its = sessions.filter { $0["host"] as? String == host["id"] as? String }
            XCTAssertEqual(host["sessionCount"] as? Int, its.count, "\(host)")
            XCTAssertEqual(host["parkedSessionCount"] as? Int, its.filter { $0["parked"] != nil }.count, "\(host)")
        }
        XCTAssertEqual(hosts.map { $0["sessionCount"] as? Int }, [3, 2, 0, 0])
        // A session whose saved host is no longer in the list keeps that id, which is no host's.
        XCTAssertEqual(sessions.map { $0["host"] as? String }, [
            "local", "local", "local", "build-host", "build-host", "retired-host",
        ])
    }

    func testAPassOfTheAppsOwnMonitorIsDatedAtItsStart() async throws {
        try startFleet(probe: { host in
            host.id == "build-host"
                ? health(of: host, cpu: 12, memory: 38, latency: 47)
                : HostHealthEvaluator.makeHealth(host: host, reachable: false)
        })
        // Until a first pass has ended the app holds no measurement of any host.
        XCTAssertEqual(try measuredAt(in: model.listHostsJSON(load: load)), [nil, nil, nil, nil])

        await model.refreshHostHealthNow(now: pass)
        let hosts = try hosts(in: model.listHostsJSON(load: load))
        XCTAssertEqual(try measuredAt(in: model.listHostsJSON(load: load)), [passAt, passAt, passAt, passAt])
        XCTAssertEqual(hosts.map { ($0["health"] as? NSDictionary)?["reachable"] as? Bool }, [
            true, true, false, false,
        ])
        XCTAssertEqual(hosts.map { ($0["health"] as? NSDictionary)?["latencyMilliseconds"] as? Int }, [
            nil, 45, nil, nil,
        ])
    }

    func testThisMacsLoadAndSwapAreReadWhenTheDocumentIsAskedFor() throws {
        try startFleet()

        // The command reads them itself, for this Mac and for no other host.
        let hosts = try hosts(in: model.handle(request("list-hosts", action: "json")))
        XCTAssertEqual(hosts.map { ($0["loadAverage"] as? [Double])?.count }, [3, nil, nil, nil])
        XCTAssertEqual((hosts[0]["loadAverage"] as? [Double])?.allSatisfy { $0 >= 0 }, true)
        XCTAssertEqual(hosts.map { $0["swapUsedBytes"] is Int }, [true, false, false, false])
        // What cannot be read is left out.
        XCTAssertEqual(try self.hosts(in: model.listHostsJSON(load: (nil, nil)))[0], [
            "id": "local", "name": "This Mac", "local": true, "sessionCount": 3, "parkedSessionCount": 2,
        ] as NSDictionary)
    }

    func testWithoutTheActionTheListIsWhatItWas() throws {
        try startFleet()

        XCTAssertEqual(model.handle(request("list-hosts")).text, """
            local  [local]  This Mac
            build-host  [ssh]  Build (ci@build-host.example)
            down-host  [ssh]  Down
            spare-host  [ssh]  Spare
            """)
    }
}
