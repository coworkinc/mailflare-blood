import Foundation

@main
enum ContentRunner {
	static func main() async throws {
		let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["BENCH_FIXTURE"]!, isDirectory: true)
		let files = try contentFixture(root)
		for index in 0..<10 {
			let sample = try await measureContent(root, files: files, batch: index)
			if index >= 2 {
				print(String(decoding: try JSONEncoder().encode(sample), as: UTF8.self))
			}
		}
	}
}
