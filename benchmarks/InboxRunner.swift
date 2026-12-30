import Dispatch
import Foundation

@main
struct InboxBenchmark {
	static func main() throws {
		let args = Array(CommandLine.arguments.dropFirst())
		guard let mode = args.first else { throw InboxBenchmarkError.usage }
		if mode == "summary" {
			try summarizeInboxSamples(Array(args.dropFirst()))
			return
		}
		guard args.count == 2 || args.count == 4, let rows = Int(args[1]), rows > 0 else {
			throw InboxBenchmarkError.usage
		}
		let scenarios = inboxScenarios(makeInboxFixture(rows))
		if mode == "parity", args.count == 2 {
			try printInboxParity(scenarios)
		} else if mode == "time", args.count == 4,
				  let warmups = Int(args[2]), warmups >= 0, let samples = Int(args[3]), samples > 0 {
			try timeInboxScenarios(scenarios, rows: rows, warmups: warmups, samples: samples)
		} else {
			throw InboxBenchmarkError.usage
		}
	}
}

func printInboxParity(_ scenarios: [InboxScenario]) throws {
	let encoder = JSONEncoder()
	encoder.outputFormatting = [.sortedKeys]
	for scenario in scenarios {
		let result = scenario.run()
		let fields: [[String]]
		switch result {
		case .rows(let rows): fields = rows.map { [$0.id] }
		case .tab(let total, let unread, let ids): fields = [[String(total), String(unread)]] + ids.map { [$0] }
		case .addresses(let groups): fields = groups.map { $0.flatMap { [$0.name ?? "", $0.email] } }
		case .actions(let grouped):
			fields = grouped.sorted { $0.account < $1.account }.map { [$0.account] + $0.messages }
		}
		print(String(decoding: try encoder.encode([[scenario.name]] + fields), as: UTF8.self))
	}
}

func timeInboxScenarios(_ scenarios: [InboxScenario], rows: Int, warmups: Int, samples: Int) throws {
	#if MAILFLARE_BLOOD_BENCH
	let variant = "Blood"
	#else
	let variant = "Swift"
	#endif
	let encoder = JSONEncoder()
	var sink = 0
	for scenario in scenarios {
		for _ in 0..<warmups { sink &+= consumeInboxOutput(scenario.run()) }
		var times: [UInt64] = []
		times.reserveCapacity(samples)
		for _ in 0..<samples {
			let begin = DispatchTime.now().uptimeNanoseconds
			let output = scenario.run()
			let end = DispatchTime.now().uptimeNanoseconds
			sink &+= consumeInboxOutput(output)
			times.append(end - begin)
		}
		let batch = InboxSampleBatch(variant: variant, workload: scenario.name, fixtureRows: rows,
									itemsPerCall: scenario.units, nanoseconds: times)
		print(String(decoding: try encoder.encode(batch), as: UTF8.self))
	}
	FileHandle.standardError.write(Data("\(variant) rows=\(rows) sink=\(sink)\n".utf8))
}

@inline(never)
func consumeInboxOutput(_ value: InboxOutput) -> Int {
	switch value {
	case .rows(let rows): return rows.count &+ (rows.first?.id.utf8.count ?? 0) &+ (rows.last?.id.utf8.count ?? 0)
	case .tab(let total, let unread, let ids): return total &+ unread &+ (ids.last?.utf8.count ?? 0)
	case .addresses(let groups): return groups.count &+ (groups.last?.last?.email.utf8.count ?? 0)
	case .actions(let groups): return groups.count &+ groups.reduce(0) { $0 &+ $1.messages.count }
	}
}

func summarizeInboxSamples(_ filenames: [String]) throws {
	let decoder = JSONDecoder()
	let batches = try filenames.flatMap { filename in
		let input = try String(contentsOfFile: filename, encoding: .utf8)
		return try input.split(separator: "\n").map { try decoder.decode(InboxSampleBatch.self, from: Data($0.utf8)) }
	}
	let keys = Set(batches.map { InboxSampleKey(rows: $0.fixtureRows, workload: $0.workload) }).sorted {
		($0.rows, $0.workload) < ($1.rows, $1.workload)
	}
	print("rows\tworkload\titems\tn/variant\tSwift p50 ms\tBlood p50 ms\tBlood/Swift\tSwift p95 ms\tBlood p95 ms")
	for key in keys {
		let matched = batches.filter { $0.fixtureRows == key.rows && $0.workload == key.workload }
		let swift = matched.filter { $0.variant == "Swift" }.flatMap(\.nanoseconds).sorted()
		let blood = matched.filter { $0.variant == "Blood" }.flatMap(\.nanoseconds).sorted()
		guard let items = matched.first?.itemsPerCall, !swift.isEmpty, swift.count == blood.count else {
			throw InboxBenchmarkError.incompleteResults
		}
		let swiftMedian = inboxPercentile(swift, 0.50)
		let bloodMedian = inboxPercentile(blood, 0.50)
		let fields = [
			String(key.rows), key.workload, String(items), String(swift.count),
			String(format: "%.4f", swiftMedian), String(format: "%.4f", bloodMedian),
			String(format: "%.2fx", bloodMedian / swiftMedian),
			String(format: "%.4f", inboxPercentile(swift, 0.95)), String(format: "%.4f", inboxPercentile(blood, 0.95)),
		]
		print(fields.joined(separator: "\t"))
	}
}

func inboxPercentile(_ sorted: [UInt64], _ fraction: Double) -> Double {
	let rank = max(1, Int((Double(sorted.count) * fraction).rounded(.up)))
	return Double(sorted[rank - 1]) / 1_000_000
}
