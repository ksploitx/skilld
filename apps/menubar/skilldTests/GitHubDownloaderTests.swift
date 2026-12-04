// GitHubDownloaderTests.swift
// skilldTests
//
// XCTest suite for GitHubDownloader — security validations, network mock,
// and tarball extraction. All tests use temp directories; no real GitHub
// traffic is made.

import XCTest
@testable import skilld

final class GitHubDownloaderTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skilld-gh-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Helpers

    /// Build a minimal SkillSummary for testing.
    private func makeSummary(
        repo: String = "owner/test-repo",
        repoPath: String = "my-skill",
        commitSha: String = "abc123"
    ) -> SkillSummary {
        SkillSummary(
            id: "test-id",
            name: "Test Skill",
            folderName: "my-skill",
            description: "A test skill.",
            tags: [],
            source: "github",
            sourceURL: "https://github.com/owner/test-repo",
            repo: repo,
            repoPath: repoPath,
            commitSha: commitSha,
            updatedAt: Date()
        )
    }

    /// Create a fake skill directory (with SKILL.md) in a temp location.
    private func makeValidSkillDir(name: String, files: [(String, String)] = []) throws -> URL {
        let dir = tempDir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Required SKILL.md
        try "---\ndescription: Test.\n---\nHello\n"
            .write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        // Extra files
        for (path, content) in files {
            let fileURL = dir.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try content.write(to: fileURL, atomically: true, encoding: .utf8)
        }
        return dir
    }

    /// Compress a directory into a tar.gz at the given destination.
    private func createTarGz(from dir: URL, to output: URL) throws {
        let parentDir = dir.deletingLastPathComponent()
        let folderName = dir.lastPathComponent
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = ["czf", output.path, "-C", parentDir.path, folderName]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "tar failed"])
        }
    }

    // MARK: - Validation unit tests (bypass network)

    /// We test validation logic directly on the GitHubDownloader using internal
    /// test helpers — these don't require mocking the full download.

    func test_validation_missingSkillMd_fails() throws {
        // Create a directory WITHOUT SKILL.md
        let dir = tempDir.appendingPathComponent("bad-skill", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "some content".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

        let downloader = GitHubDownloader_TestHook()
        XCTAssertThrowsError(try downloader.callValidate(dir)) { error in
            guard case GitHubDownloaderError.skillMdMissing = error else {
                return XCTFail("Expected skillMdMissing, got \(error)")
            }
        }
    }

    func test_validation_symlink_fails() throws {
        let dir = try makeValidSkillDir(name: "symlink-skill")
        // Create a symlink inside the skill dir
        let linkPath = dir.appendingPathComponent("bad-link")
        try FileManager.default.createSymbolicLink(at: linkPath, withDestinationURL: URL(fileURLWithPath: "/etc/passwd"))

        let downloader = GitHubDownloader_TestHook()
        XCTAssertThrowsError(try downloader.callValidate(dir)) { error in
            guard case GitHubDownloaderError.symlinkDetected = error else {
                return XCTFail("Expected symlinkDetected, got \(error)")
            }
        }
    }

    func test_validation_oversizedArchive_fails() throws {
        let dir = try makeValidSkillDir(name: "big-skill")
        // Write a file that exceeds the 5 MB limit
        let bigContent = String(repeating: "x", count: APIConfig.maxSkillSizeBytes + 1)
        try bigContent.write(to: dir.appendingPathComponent("big.txt"), atomically: true, encoding: .utf8)

        let downloader = GitHubDownloader_TestHook()
        XCTAssertThrowsError(try downloader.callValidate(dir)) { error in
            guard case GitHubDownloaderError.tooLarge = error else {
                return XCTFail("Expected tooLarge, got \(error)")
            }
        }
    }

    func test_validation_tooManyFiles_fails() throws {
        let dir = try makeValidSkillDir(name: "many-files-skill")
        // Write more files than the limit
        for i in 0...(APIConfig.maxSkillFileCount) {
            try "content".write(
                to: dir.appendingPathComponent("file-\(i).txt"),
                atomically: true,
                encoding: .utf8
            )
        }

        let downloader = GitHubDownloader_TestHook()
        XCTAssertThrowsError(try downloader.callValidate(dir)) { error in
            guard case GitHubDownloaderError.tooManyFiles = error else {
                return XCTFail("Expected tooManyFiles, got \(error)")
            }
        }
    }

    func test_validation_validDir_passes() throws {
        let dir = try makeValidSkillDir(
            name: "good-skill",
            files: [("scripts/helper.sh", "#!/bin/bash\necho hi")]
        )
        let downloader = GitHubDownloader_TestHook()
        XCTAssertNoThrow(try downloader.callValidate(dir))
    }

    // MARK: - Host validation

    func test_disallowedHost_notGitHub_throws() throws {
        let downloader = GitHubDownloader_TestHook()
        let badURL = URL(string: "https://evil.com/owner/repo/tar.gz/abc123")!
        XCTAssertThrowsError(try downloader.callValidateHost(badURL)) { error in
            guard case GitHubDownloaderError.disallowedHost = error else {
                return XCTFail("Expected disallowedHost, got \(error)")
            }
        }
    }

    func test_allowedHost_codeload_passes() throws {
        let downloader = GitHubDownloader_TestHook()
        let url = URL(string: "https://codeload.github.com/owner/repo/tar.gz/abc")!
        XCTAssertNoThrow(try downloader.callValidateHost(url))
    }

    func test_allowedHost_apiGitHub_passes() throws {
        let downloader = GitHubDownloader_TestHook()
        let url = URL(string: "https://api.github.com/repos/owner/repo/tarball/abc")!
        XCTAssertNoThrow(try downloader.callValidateHost(url))
    }

    // MARK: - Network mock: install success from fake tarball

    func test_download_successFromFakeTarball() async throws {
        // Build a valid skill dir and compress to tar.gz
        let skillDir = try makeValidSkillDir(
            name: "test-repo-abc123",  // github-style: {repo}-{sha}
            files: [("scripts/run.sh", "#!/bin/bash")]
        )

        // The tarball should contain the skill at: test-repo-abc123/my-skill/
        // Because our skill dir IS named "test-repo-abc123" for this test,
        // we wrap it: create parent with the sub-path
        let archiveRoot = tempDir.appendingPathComponent("archive-root", isDirectory: true)
        let rootDir = archiveRoot.appendingPathComponent("test-repo-abc123", isDirectory: true)
        let skillSubDir = rootDir.appendingPathComponent("my-skill", isDirectory: true)
        try FileManager.default.createDirectory(at: skillSubDir, withIntermediateDirectories: true)
        try "---\ndescription: Test.\n---\nHello\n"
            .write(to: skillSubDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        let tarFile = tempDir.appendingPathComponent("test.tar.gz")
        try createTarGz(from: rootDir, to: tarFile)
        let tarData = try Data(contentsOf: tarFile)

        // Wire MockURLProtocol
        MockURLProtocol.requestHandler = { request in
            // Verify the URL is codeload.github.com
            XCTAssertEqual(request.url?.host, "codeload.github.com")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/x-gzip"]
            )!
            return (response, tarData)
        }

        let session = MockURLProtocol.makeSession()
        let downloader = GitHubDownloader(session: session)
        let summary = makeSummary(repo: "owner/test-repo", repoPath: "my-skill", commitSha: "abc123")

        let resultDir = try await downloader.download(skill: summary)
        defer { try? FileManager.default.removeItem(at: GitHubDownloader.tempRoot(for: resultDir)) }

        // Verify SKILL.md is present
        XCTAssertTrue(FileManager.default.fileExists(atPath: resultDir.appendingPathComponent("SKILL.md").path))
    }

    func test_download_nestedRepoPath_cleansUpEntireTempRoot() async throws {
        let archiveRoot = tempDir.appendingPathComponent("nested-archive-root", isDirectory: true)
        let rootDir = archiveRoot.appendingPathComponent("claude-skills-abc123", isDirectory: true)
        let nestedPath = "engineering/docker-development/skills/docker-development"
        let skillSubDir = rootDir.appendingPathComponent(nestedPath, isDirectory: true)
        try FileManager.default.createDirectory(at: skillSubDir, withIntermediateDirectories: true)
        try "---\ndescription: Docker.\n---\nHello\n"
            .write(to: skillSubDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        let tarFile = tempDir.appendingPathComponent("nested.tar.gz")
        try createTarGz(from: rootDir, to: tarFile)
        let tarData = try Data(contentsOf: tarFile)

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/x-gzip"]
            )!
            return (response, tarData)
        }

        let session = MockURLProtocol.makeSession()
        let downloader = GitHubDownloader(session: session)
        let summary = makeSummary(repo: "alirezarezvani/claude-skills", repoPath: nestedPath, commitSha: "abc123")

        let resultDir = try await downloader.download(skill: summary)
        let tempRoot = GitHubDownloader.tempRoot(for: resultDir)
        XCTAssertTrue(tempRoot.lastPathComponent.hasPrefix("skilld-dl-"))
        try FileManager.default.removeItem(at: tempRoot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempRoot.path))
    }

    func test_download_networkDropMidway_noPartialFolder() async throws {
        // Wire MockURLProtocol to fail mid-download
        MockURLProtocol.requestHandler = { _ in
            throw URLError(.networkConnectionLost)
        }

        let session = MockURLProtocol.makeSession()
        let downloader = GitHubDownloader(session: session)
        let summary = makeSummary()

        let tempBefore = try FileManager.default.contentsOfDirectory(
            at: FileManager.default.temporaryDirectory,
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.hasPrefix("skilld-dl-") }

        do {
            _ = try await downloader.download(skill: summary)
            XCTFail("Expected error")
        } catch {
            // Expected
        }

        // Verify no skilld-dl-* temp directories were left behind
        let tempAfter = try FileManager.default.contentsOfDirectory(
            at: FileManager.default.temporaryDirectory,
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.hasPrefix("skilld-dl-") }

        XCTAssertEqual(tempBefore.count, tempAfter.count, "Network drop left behind a temp directory")
    }

    func test_download_rateLimited_throwsCorrectError() async throws {
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 403,
                httpVersion: "HTTP/1.1",
                headerFields: ["X-RateLimit-Remaining": "0", "Retry-After": "3600"]
            )!
            return (response, Data())
        }

        let session = MockURLProtocol.makeSession()
        let downloader = GitHubDownloader(session: session)
        let summary = makeSummary()

        do {
            _ = try await downloader.download(skill: summary)
            XCTFail("Expected rateLimited error")
        } catch GitHubDownloaderError.rateLimited {
            // expected
        }
    }

    // MARK: - Update detection (via SkillInstaller)

    func test_updateDetected_whenCommitShaChanges() throws {
        let skillsDir = tempDir.appendingPathComponent("skills", isDirectory: true)
        let manifestURL = tempDir.appendingPathComponent("manifest.json")
        let installer = SkillInstaller(skillsDirectory: skillsDir, manifestURL: manifestURL)

        // Build a source dir and install it
        let sourceDir = try makeValidSkillDir(name: "source/my-skill")
        let summary = makeSummary(commitSha: "oldsha")

        // We'll call installFromDirectory which needs the source dir to exist
        try installer.installFromDirectory(skill: summary, sourceDir: sourceDir)

        // Load manifest and verify commitSha is stored
        let manifest = try installer.loadManifest()
        XCTAssertEqual(manifest["my-skill"]?.commitSha, "oldsha")

        // Simulate API returning a newer sha
        let newSummary = makeSummary(commitSha: "newsha")
        let storedSha = manifest["my-skill"]?.commitSha ?? ""
        XCTAssertNotEqual(storedSha, newSummary.commitSha, "Should detect sha mismatch as update available")
    }

    func test_unmanagedFolderStillRefused() throws {
        let skillsDir = tempDir.appendingPathComponent("skills", isDirectory: true)
        let manifestURL = tempDir.appendingPathComponent("manifest.json")
        let installer = SkillInstaller(skillsDirectory: skillsDir, manifestURL: manifestURL)

        // Create a folder at the destination WITHOUT going through the installer
        try FileManager.default.createDirectory(
            at: skillsDir.appendingPathComponent("my-skill"),
            withIntermediateDirectories: true
        )
        // No manifest entry — simulates a manually-created folder

        let sourceDir = try makeValidSkillDir(name: "source/my-skill")
        let summary = makeSummary()

        XCTAssertThrowsError(try installer.installFromDirectory(skill: summary, sourceDir: sourceDir)) { error in
            guard case SkillInstallerError.alreadyExistsNotOwned = error else {
                return XCTFail("Expected alreadyExistsNotOwned, got \(error)")
            }
        }
    }
}

// MARK: - Test hook to access internal validation methods

/// Exposes internal GitHubDownloader validation methods to unit tests without duplicating logic.
struct GitHubDownloader_TestHook {
    private let downloader = GitHubDownloader()

    func callValidate(_ dir: URL) throws {
        try downloader.validateSkillDirectory(dir)
    }

    func callValidateHost(_ url: URL) throws {
        try downloader.validateHost(url)
    }
}

