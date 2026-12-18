import Foundation
import SwiftParser
import SwiftSyntax

struct ImportFact: Encodable {
    let module: String
    let line: Int
}

struct SourceFacts: Encodable {
    let imports: [ImportFact]
    let suppressions: [Int]
}

final class ImportCollector: SyntaxVisitor {
    let locations: SourceLocationConverter
    var imports: [ImportFact] = []

    init(locations: SourceLocationConverter) {
        self.locations = locations
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: ImportDeclSyntax) -> SyntaxVisitorContinueKind {
        if let component = node.path.first {
            let module = component.name.text.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
            let line = locations.location(for: node.importKeyword.positionAfterSkippingLeadingTrivia).line
            imports.append(ImportFact(module: module, line: line))
        }
        return .skipChildren
    }
}

func suppressionLines(
    in trivia: Trivia, startingAt start: AbsolutePosition, locations: SourceLocationConverter
) -> [Int] {
    var position = start
    var lines: [Int] = []
    for piece in trivia {
        switch piece {
        case .lineComment(let comment), .docLineComment(let comment),
            .blockComment(let comment), .docBlockComment(let comment):
            if let match = comment.range(of: #"swiftlint:disable\b"#, options: .regularExpression) {
                let offset = comment[..<match.lowerBound].utf8.count
                lines.append(locations.location(for: position.advanced(by: offset)).line)
            }
        default:
            break
        }
        position = position.advanced(by: piece.sourceLength.utf8Length)
    }
    return lines
}

let paths = try JSONDecoder().decode([String].self, from: FileHandle.standardInput.readDataToEndOfFile())
var result: [String: SourceFacts] = [:]
for path in paths {
    let source = try String(contentsOfFile: path, encoding: .utf8)
    let tree = Parser.parse(source: source)
    let locations = SourceLocationConverter(fileName: path, tree: tree)
    let collector = ImportCollector(locations: locations)
    collector.walk(tree)
    let suppressions = tree.tokens(viewMode: .sourceAccurate).flatMap { token in
        suppressionLines(in: token.leadingTrivia, startingAt: token.position, locations: locations)
            + suppressionLines(
                in: token.trailingTrivia, startingAt: token.endPositionBeforeTrailingTrivia, locations: locations)
    }
    result[path] = SourceFacts(imports: collector.imports, suppressions: suppressions)
}
FileHandle.standardOutput.write(try JSONEncoder().encode(result))
