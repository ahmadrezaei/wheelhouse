import Foundation
import Testing
@testable import WheelhouseKit

@Suite("Semantic versions")
struct SemanticVersionTests {
    private func v(_ s: String) throws -> SemanticVersion { try #require(SemanticVersion(s), "\(s)") }

    @Test func ordersAsTheSpecificationSays() throws {
        let ordered = ["0.9.9", "1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2", "1.0.0-beta.11",
                       "1.0.0-rc.1", "1.0.0", "1.0.1", "1.2.0", "1.10.0", "2.0.0", "10.0.0"]
        for (a, b) in zip(ordered, ordered.dropFirst()) {
            #expect(try v(a) < v(b), "\(a) < \(b)")
            #expect(try !(v(b) < v(a)))
        }
    }

    @Test func leadingVAndBuildMetadataDoNotChangeTheOrder() throws {
        #expect(try !(v("v1.2.3") < v("1.2.3")) && !(v("1.2.3") < v("v1.2.3")))
        #expect(try !(v("1.2.3+build.9") < v("1.2.3+build.1")) && !(v("1.2.3+build.1") < v("1.2.3")))
        #expect(try v("1.2.3+zzz") < v("1.2.4"))
        #expect(try v("1.2") < v("1.2.1"))
        #expect(try v("1.0.0-9") < v("1.0.0-10"))
        #expect(try v("1.0.0-99999999999999999999") < v("1.0.0-100000000000000000000"))
    }

    @Test(arguments: ["", "v", "one", "1..2", "1.2.3.4", "-1.0.0", "1.0.0-", "1.0.0-a..b", "1.0.0+", "1.0.0-é", "99999999999999999999.0.0",
                      "1.0.x", "1.0.0 ", String(repeating: "1", count: 400)])
    func refusesWhatIsNotAVersion(_ text: String) {
        #expect(SemanticVersion(text) == nil)
    }
}

@Suite("Chart updates")
struct ChartUpdatesTests {
    private func chart(_ repo: String, _ versions: [String], home: String? = nil, maintainers: [String] = [], sources: [String] = [],
                       deprecated: Bool = false, name: String = "redis") -> HelmRepositoryIndex {
        let all = versions.map { HelmChartVersion(version: $0, appVersion: nil, created: nil, deprecated: deprecated) }
        let summary = HelmChartSummary(repository: repo, name: name, latest: all[0], versions: all, description: nil, icon: nil, home: home,
                                       keywords: [], maintainers: maintainers, sources: sources)
        return HelmRepositoryIndex(repository: repo, generated: nil, charts: [summary], sourceSize: 0, sourceModified: 0)
    }

    @Test func oneCorroboratedRepositoryIsAFact() {
        let installed = ChartUpdates.Installed(chart: "redis", version: "18.2.0")
        let result = ChartUpdates.check(installed, indexes: ["bitnami": chart("bitnami", ["18.4.1", "18.2.0"]), "other": chart("other", ["99.0.0"])])
        #expect(result.text(installed: "18.2.0") == "18.2.0 → 18.4.1")
        #expect(result.candidate?.reference == "bitnami/redis")
        #expect(result.candidate?.bump == .minor)
    }

    @Test func noCorroborationIsOnlyEverPossibly() {
        let installed = ChartUpdates.Installed(chart: "redis", version: "1.0.0", home: "https://a.example")
        let result = ChartUpdates.check(installed, indexes: ["other": chart("other", ["2.0.0"], home: "https://b.example")])
        #expect(result.text(installed: "1.0.0") == "Possibly 2.0.0 in other")
    }

    @Test func severalCorroboratedRepositoriesArePossibly() {
        let installed = ChartUpdates.Installed(chart: "redis", version: "1.0.0")
        let result = ChartUpdates.check(installed, indexes: ["a": chart("a", ["1.1.0", "1.0.0"]), "b": chart("b", ["1.2.0", "1.0.0"])])
        guard case .possible(let best, let others) = result else { Issue.record("\(result)"); return }
        #expect(best.repository == "b" && others == ["a"])
    }

    @Test(arguments: [("home", "https://redis.io/"), ("maintainers", ""), ("sources", "")])
    func otherFactsCorroborateToo(_ kind: String, _ home: String) {
        var installed = ChartUpdates.Installed(chart: "redis", version: "1.0.0")
        var index = chart("a", ["1.1.0"])
        switch kind {
        case "home": installed.home = "http://redis.io"; index = chart("a", ["1.1.0"], home: home)
        case "maintainers": installed.maintainers = ["Ops Team"]; index = chart("a", ["1.1.0"], maintainers: ["ops team"])
        default: installed.sources = ["https://github.com/x/y.git"]; index = chart("a", ["1.1.0"], sources: ["https://github.com/x/y"])
        }
        guard case .available = ChartUpdates.check(installed, indexes: ["a": index]) else { Issue.record(Comment(rawValue: kind)); return }
    }

    @Test func preReleasesOnlyWhenOneIsInstalled() {
        let index = ["a": chart("a", ["2.0.0-rc.1", "1.0.0", "1.0.0-rc.1"])]
        #expect(ChartUpdates.check(.init(chart: "redis", version: "1.0.0"), indexes: index) .preferredReference == "a/redis")
        #expect(ChartUpdates.check(.init(chart: "redis", version: "1.0.0-rc.1"), indexes: index).candidate?.version == "2.0.0-rc.1")
    }

    @Test func deprecatedChartsAreMarkedAndUnknownsStayQuiet() {
        let installed = ChartUpdates.Installed(chart: "redis", version: "1.0.0")
        #expect(ChartUpdates.check(installed, indexes: ["a": chart("a", ["1.1.0", "1.0.0"], deprecated: true)]).candidate?.deprecated == true)
        #expect(ChartUpdates.check(installed, indexes: [:]) == .unknown)
        #expect(ChartUpdates.check(installed, indexes: ["a": chart("a", ["2.0.0"], name: "mysql")]) == .unknown)
        #expect(ChartUpdates.check(.init(chart: "redis", version: "latest"), indexes: ["a": chart("a", ["2.0.0"])]) == .unknown)
    }

    @Test func aPlainUpgradeNeverGuessesARepository() {
        let installed = ChartUpdates.Installed(chart: "redis", version: "1.0.0")
        // Alphabetically first, but nothing ties the release to it.
        let stranger = chart("aaa", ["0.1.0"], home: "https://x.example")
        let own = chart("zzz", ["1.0.0"])
        #expect(ChartUpdates.check(installed, indexes: ["aaa": stranger, "zzz": own]).preferredReference == "zzz/redis")
        // A newer chart of the same name elsewhere is a "possibly", never a preselection.
        let newer = chart("aaa", ["2.0.0"], home: "https://x.example")
        let possible = ChartUpdates.check(installed, indexes: ["aaa": newer])
        #expect(possible.candidate?.reference == "aaa/redis" && possible.preferredReference == nil)
        #expect(ChartUpdates.check(installed, indexes: ["b": chart("b", ["1.0.0"]), "c": chart("c", ["1.0.0"])]).preferredReference == nil)
        #expect(ChartUpdates.check(installed, indexes: ["b": chart("b", ["1.1.0", "1.0.0"]), "c": chart("c", ["1.2.0", "1.0.0"])]).preferredReference == nil)
    }

    @Test func aDeprecatedChartWithNothingNewerIsStillMarked() {
        let result = ChartUpdates.check(.init(chart: "redis", version: "1.0.0"), indexes: ["a": chart("a", ["1.0.0"], deprecated: true)])
        #expect(result.isDeprecated && result.candidate == nil)
    }

    @Test func manyReleasesAreCheckedTogether() async {
        let installed = ["x": ChartUpdates.Installed(chart: "redis", version: "1.0.0")]
        let results = await ChartUpdates.check(all: installed, indexes: ["a": chart("a", ["2.0.0", "1.0.0"])])
        #expect(results["x"]?.candidate?.version == "2.0.0")
    }

    @Test func halfADayPastTheWeekIsOld() {
        let now = Date(timeIntervalSince1970: 100 * 86_400)
        #expect(ChartUpdates.staleIndexDays(lastUpdated: ["a": now.addingTimeInterval(-7.5 * 86_400)], now: now) == 7)
        #expect(ChartUpdates.staleIndexDays(lastUpdated: ["a": now.addingTimeInterval(-7 * 86_400)], now: now) == nil)
    }

    @Test func indexAgeIsSaidAfterAWeek() {
        let now = Date(timeIntervalSince1970: 100 * 86_400)
        #expect(ChartUpdates.staleIndexDays(lastUpdated: ["a": now.addingTimeInterval(-6 * 86_400)], now: now) == nil)
        #expect(ChartUpdates.staleIndexDays(lastUpdated: ["a": now, "b": now.addingTimeInterval(-12 * 86_400)], now: now) == 12)
        #expect(ChartUpdates.staleIndexDays(lastUpdated: [:], now: now) == nil)
    }

    @Test func indexParsingKeepsSources() throws {
        let text = """
        apiVersion: v1
        entries:
          redis:
          - version: 1.0.0
            sources:
            - https://github.com/x/y
        """
        let index = try HelmRepositories.parseIndex(Data(text.utf8), repository: "a")
        #expect(index.charts.first?.sources == ["https://github.com/x/y"])
    }
}
