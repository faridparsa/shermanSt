import Foundation
import ShermanStCore

func runDocumentationSearchIndexChecks() -> Int {
    var passed = 0

    func expect(_ condition: Bool, _ message: String) {
        if !condition {
            fatalError("FAIL [DocumentationSearchIndexChecks]: \(message)")
        }
        passed += 1
    }

    // 1. Parse markdown with category, sections, H3 subsections, inline comments in bash fences, and code blocks
    let gatekeeperDocMarkdown = """
    # First Launch, Gatekeeper & Permissions

    > **Category:** Getting Started

    How to open Sherman St cleanly on macOS on your very first run.

    ---

    ## Bypassing macOS Gatekeeper

    Click Done and use Open Anyway, or run the quarantine removal command:

    ```bash
    # Not a markdown H1 heading inside code block!
    ## Not a section heading inside code block!
    xattr -dr com.apple.quarantine "/Applications/Sherman St.app"
    ```

    ### Screen Recording Permission

    Toggle Screen Recording ON and click Quit & Reopen.
    """

    let doc1 = DocumentationParser.parse(
        fileName: "02-first-launch-gatekeeper-and-permissions.md",
        markdown: gatekeeperDocMarkdown
    )
    expect(doc1.title == "First Launch, Gatekeeper & Permissions", "parses H1 title")
    expect(doc1.category == "Getting Started", "parses category directive")
    expect(doc1.order == 2, "parses numeric file order prefix")
    expect(doc1.sections.count == 2, "ignores # and ## inside fenced bash block and produces exact 2 sections")
    expect(doc1.sections[0].heading == "Bypassing macOS Gatekeeper", "extracts H2 heading")
    expect(doc1.sections[0].level == 2, "records H2 level")
    expect(doc1.sections[0].codeBlocks.count == 1, "extracts fenced code block")
    expect(doc1.sections[0].codeBlocks[0].language == "bash", "extracts code block language")
    expect(doc1.sections[0].codeBlocks[0].code.contains("xattr -dr com.apple.quarantine"), "preserves code contents")
    expect(doc1.sections[1].heading == "Screen Recording Permission", "extracts H3 heading")
    expect(doc1.sections[1].level == 3, "records H3 level")

    // 2. Strict ranking hierarchy: Title Match > Heading Match > Body/Code Match
    let docTitleHit = DocumentationParser.parse(
        fileName: "03-codex-guide.md",
        markdown: """
        # OpenAI Codex Setup

        > **Category:** Connections

        Connect your CLI cleanly.
        """
    )
    let docHeadingHit = DocumentationParser.parse(
        fileName: "04-other.md",
        markdown: """
        # General Client Guide

        > **Category:** Reference

        General overview.

        ## Codex Integration Notes

        Configure settings here.
        """
    )
    let docBodyHit = DocumentationParser.parse(
        fileName: "05-cli.md",
        markdown: """
        # Command Reference

        > **Category:** Reference

        ## Terminal Examples

        You can also launch codex with --local-mode.
        """
    )

    let ranked = DocumentationSearchEngine.search(
        query: "codex",
        in: [docBodyHit, docHeadingHit, docTitleHit]
    )
    expect(ranked.count == 3, "finds all 3 matching docs")
    expect(ranked[0].fileName == "03-codex-guide.md", "title match ranks #1")
    expect(ranked[1].fileName == "04-other.md", "heading match ranks #2 above body match")
    expect(ranked[2].fileName == "05-cli.md", "body match ranks #3")
    expect(ranked[1].matchingSectionHeading == "Codex Integration Notes", "captures matching section heading for deep link")

    // 3. Multi-word token matching across prose and code blocks + snippet + limit
    let geminiDoc = DocumentationParser.parse(
        fileName: "08-gemini.md",
        markdown: """
        # Connecting AI Clients

        > **Category:** Connections

        ## 1-Click Stdio Clients

        Configure Gemini CLI cleanly in `~/.gemini/settings.json`.

        ```bash
        gemini mcp add sherman-st
        ```
        """
    )
    let allDocs = [doc1, docTitleHit, docHeadingHit, docBodyHit, geminiDoc]
    let geminiHits = DocumentationSearchEngine.search(query: "gemini cli", in: allDocs)
    expect(geminiHits.count == 1 && geminiHits[0].fileName == "08-gemini.md", "multi-word query matches section body")
    expect(geminiHits[0].matchingSectionHeading == "1-Click Stdio Clients", "reports matching section heading for multi-word hit")

    let codeHit = DocumentationSearchEngine.search(query: "com.apple.quarantine", in: allDocs)
    expect(codeHit.count == 1 && codeHit[0].fileName == doc1.fileName, "matches fenced code block contents")
    expect(codeHit[0].snippet.localizedCaseInsensitiveContains("quarantine"), "snippet highlights matched region")

    // 4. Empty query returns ordered guides bounded by limit
    let emptyHits = DocumentationSearchEngine.search(query: "   ", in: allDocs, limit: 2)
    expect(emptyHits.count == 2 && emptyHits[0].fileName == doc1.fileName, "empty query returns ordered docs honoring limit")

    // 5. Fallback metadata when file has no explicit H1 or Category
    let bareDoc = DocumentationParser.parse(
        fileName: "09-virtual-display.md",
        markdown: "Plain text about virtual display coordinates."
    )
    expect(bareDoc.title == "Virtual Display", "humanizes filename when H1 missing")
    expect(bareDoc.category == "Reference", "assigns default category when missing")
    expect(bareDoc.sections.count == 1 && bareDoc.sections[0].heading == "Overview", "retains intro prose as Overview section")

    return passed
}
