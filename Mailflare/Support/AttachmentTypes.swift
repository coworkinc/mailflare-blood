struct AttachmentSelection: Encodable {
	struct Candidate: Encodable {
		let path: String
		let bytes: UInt64
		let directory: Bool
	}

	let existing: [String]
	let candidates: [Candidate]
}
