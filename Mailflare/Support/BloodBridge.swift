import Foundation

// Blood borrows both buffers only for the duration of each call.
func bloodBytes(capacity: Int, write: (UnsafeMutableBufferPointer<UInt8>) -> UInt64) -> Data? {
	var result = Data(count: max(capacity, 1))
	for _ in 0..<2 {
		let size = result.withUnsafeMutableBytes { raw in write(raw.bindMemory(to: UInt8.self)) }
		guard blood_last_trap_code() == 0, let count = Int(exactly: size) else { return nil }
		if count <= result.count {
			result.count = count
			return result
		}
		result.count = count
	}
	return nil
}

func bloodText(_ text: String, transform: (UnsafeBufferPointer<UInt8>, UnsafeMutableBufferPointer<UInt8>) -> UInt64) -> String? {
	var source = text
	return source.withUTF8 { bytes in
		// Results that fit are written straight into the new string's storage.
		let capacity = bytes.count + 64
		var complete = false
		let direct = String(unsafeUninitializedCapacity: capacity) { output in
			let size = transform(bytes, output)
			guard blood_last_trap_code() == 0, size <= UInt64(capacity) else { return 0 }
			complete = true
			return Int(size)
		}
		if complete { return direct }
		return bloodBytes(capacity: capacity) { output in transform(bytes, output) }
			.map { String(decoding: $0, as: UTF8.self) }
	}
}

func bloodData(_ source: Data, capacity: Int, transform: (UnsafeBufferPointer<UInt8>, UnsafeMutableBufferPointer<UInt8>) -> UInt64) -> Data? {
	source.withUnsafeBytes { raw in
		bloodBytes(capacity: capacity) { output in transform(raw.bindMemory(to: UInt8.self), output) }
	}
}
