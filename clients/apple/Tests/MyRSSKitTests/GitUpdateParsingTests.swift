import MyRSSKit
import Testing

struct GitUpdateParsingTests {
    @Test func parsesGitCountsAndDetectsAnUpdate() {
        let comparison = GitVersionComparison.parse("0\t3\n")
        #expect(comparison?.localOnly == 0)
        #expect(comparison?.remoteOnly == 3)
        #expect(comparison?.status == .available(3))
    }

    @Test func recognizesCurrentAheadAndDivergedVersions() {
        #expect(GitVersionComparison.parse("0 0")?.status == .current)
        #expect(GitVersionComparison.parse("2 0")?.status == .current)
        #expect(GitVersionComparison.parse("2 4")?.status == .diverged)
    }

    @Test(arguments: ["", "0", "0 1 2", "-1 2", "hello 2", "1.5 2"])
    func rejectsMalformedCounts(_ output: String) {
        #expect(GitVersionComparison.parse(output) == nil)
    }

    @Test func trimsAndLimitsCommitSubjects() {
        let lines = GitCommitLog.parse(" a1b2c3 Fix sync  \n\n d4e5f6 Improve menu\n third\n", limit: 2)
        #expect(lines == ["a1b2c3 Fix sync", "d4e5f6 Improve menu"])
        #expect(GitCommitLog.parse("anything", limit: 0).isEmpty)
    }
}
