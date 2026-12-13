public enum DurationParser {
  public static func parse(_ text: String) throws -> Double {
    var total = 0
    var number = 0
    var hasDigits = false

    for byte in text.utf8 {
      if (48...57).contains(byte) {
        let (shifted, shiftOverflow) = number.multipliedReportingOverflow(by: 10)
        let (value, digitOverflow) = shifted.addingReportingOverflow(Int(byte - 48))
        guard !shiftOverflow, !digitOverflow else { throw CredentialError.invalidDuration }
        number = value
        hasDigits = true
        continue
      }

      let unit: Int
      switch byte {
      case 115: unit = 1
      case 109: unit = 60
      case 104: unit = 3_600
      case 100: unit = 86_400
      default: throw CredentialError.invalidDuration
      }
      guard hasDigits else { throw CredentialError.invalidDuration }
      let (seconds, unitOverflow) = number.multipliedReportingOverflow(by: unit)
      let (sum, totalOverflow) = total.addingReportingOverflow(seconds)
      guard !unitOverflow, !totalOverflow else { throw CredentialError.invalidDuration }
      total = sum
      number = 0
      hasDigits = false
    }

    guard !hasDigits, total > 0 else { throw CredentialError.invalidDuration }
    return Double(total)
  }
}
