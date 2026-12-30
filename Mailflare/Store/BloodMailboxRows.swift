import MailflareCore

func bloodCandidateStates(_ candidates: [MessageSummary], matching matches: (MessageSummary) -> Bool) -> [UInt8] {
	candidates.map { matches($0) ? ($0.seen ? 2 : 1) : 0 }
}

func bloodMailboxRows(
	_ candidates: [MessageSummary], appending additional: [MessageSummary] = [], states: [UInt8]? = nil, unreadOnly: Bool = false,
	order: BloodRowOrder = .source, duplicates: BloodRowDuplicates = .keep, limit: Int? = nil
) -> [MessageSummary] {
	let inputCount = candidates.count + additional.count
	guard inputCount > 0 else { return [] }
	var flags = states ?? []
	if states == nil && (order == .source || unreadOnly) {
		flags = candidates.map { $0.seen ? 2 : 1 }
		if !additional.isEmpty { flags.append(contentsOf: additional.lazy.map { $0.seen ? 2 : 1 }) }
	}
	let identities = bloodRowIdentities(candidates, additional: additional, states: states, duplicates: duplicates)
	var dates: [Int64] = []
	if order != .source {
		dates = candidates.map { $0.receivedAt }
		if !additional.isEmpty { dates.append(contentsOf: additional.lazy.map { $0.receivedAt }) }
	}
	let cap = min(inputCount, limit ?? inputCount)
	var indices = [UInt64](repeating: 0, count: cap)
	let count = dates.withUnsafeBufferPointer { dates in
		flags.withUnsafeBufferPointer { flags in
			identities.withUnsafeBufferPointer { identities in
				indices.withUnsafeMutableBufferPointer { output in
					mf_mailbox_rows(dates.baseAddress, dates.count, flags.baseAddress, flags.count,
									identities.baseAddress, identities.count, duplicates.localCount,
									duplicates.kind, order.rawValue, unreadOnly, UInt64(cap), output.baseAddress, output.count)
				}
			}
		}
	}
	guard blood_last_trap_code() == 0, count <= UInt64(indices.count) else { return [] }
	if additional.isEmpty { return indices.prefix(Int(count)).map { candidates[Int($0)] } }
	return indices.prefix(Int(count)).map {
		let index = Int($0)
		return index < candidates.count ? candidates[index] : additional[index - candidates.count]
	}
}

private func bloodRowIdentities(
	_ candidates: [MessageSummary], additional: [MessageSummary], states: [UInt8]?, duplicates: BloodRowDuplicates
) -> [UInt64] {
	let count = candidates.count + additional.count
	var ids: [String: UInt64] = [:]
	func assign(_ key: String) -> UInt64 {
		if let ordinal = ids[key] { return ordinal }
		let ordinal = UInt64(ids.count + 1)
		ids[key] = ordinal
		return ordinal
	}
	switch duplicates {
	case .keep: return []
	case .omitLocalMatches(let localCount):
		var identities = [UInt64](repeating: 0, count: count)
		if localCount == candidates.count {
			ids.reserveCapacity(additional.count)
			for index in additional.indices where states?[localCount + index] != 0 {
				identities[localCount + index] = assign(additional[index].id)
			}
			guard !ids.isEmpty else { return identities }
			for index in candidates.indices where states?[index] != 0 {
				identities[index] = ids[candidates[index].id] ?? 0
			}
			return identities
		}
		// Support an already-combined buffer with a local/server split inside either array.
		func id(_ index: Int) -> String {
			index < candidates.count ? candidates[index].id : additional[index - candidates.count].id
		}
		for index in localCount..<count where states?[index] != 0 {
			identities[index] = assign(id(index))
		}
		guard !ids.isEmpty else { return identities }
		for index in 0..<localCount where states?[index] != 0 {
			identities[index] = ids[id(index)] ?? 0
		}
		return identities
	case .firstOnly:
		var identities = [UInt64](repeating: 0, count: count)
		for index in candidates.indices where states?[index] != 0 {
			identities[index] = assign(candidates[index].id)
		}
		for index in additional.indices where states?[candidates.count + index] != 0 {
			identities[candidates.count + index] = assign(additional[index].id)
		}
		return identities
	}
}

func bloodActionBatches(_ owners: [(account: String, message: String)]) -> [(account: String, messages: [String])] {
	var ordinals: [String: UInt64] = [:]
	let accounts = owners.map { owner -> UInt64 in
		if let ordinal = ordinals[owner.account] { return ordinal }
		let ordinal = UInt64(ordinals.count)
		ordinals[owner.account] = ordinal
		return ordinal
	}
	var positions = [UInt64](repeating: 0, count: owners.count)
	var boundaries = [UInt8](repeating: 0, count: owners.count)
	let success = accounts.withUnsafeBufferPointer { accounts in
		positions.withUnsafeMutableBufferPointer { positions in
			boundaries.withUnsafeMutableBufferPointer { boundaries in
				mf_group_mail_actions(accounts.baseAddress, accounts.count, UInt64(ordinals.count), positions.baseAddress, positions.count,
									  boundaries.baseAddress, boundaries.count)
			}
		}
	}
	guard success, blood_last_trap_code() == 0 else { return [] }
	var groups: [(account: String, messages: [String])] = []
	for (position, boundary) in zip(positions, boundaries) {
		let owner = owners[Int(position)]
		if boundary != 0 {
			groups.append((owner.account, [owner.message]))
		} else if let last = groups.indices.last {
			groups[last].messages.append(owner.message)
		}
	}
	return groups
}
