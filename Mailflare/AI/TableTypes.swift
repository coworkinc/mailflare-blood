struct TablePage: Decodable {
	let header: [String]
	let rows: [[String]]
	let total, matched, offset: Int
}
