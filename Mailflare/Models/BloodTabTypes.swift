struct BloodTabRule {
	let kind: CustomTab.Rule.Kind
	let terms: [String]
	/// ASCII-folded form of each term, or nil when only Foundation can judge it.
	let folded: [[UInt8]?]
	let words: [Int64]
}

struct BloodTabPlan {
	let groups: [UInt8]
	let words: [Int64]
	let textRules: [BloodTabRule]
	let needsDates: Bool
	let needsOtherFlags: Bool
}
