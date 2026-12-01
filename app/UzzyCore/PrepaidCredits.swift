import Foundation

extension Cursor {
    static func prepaidRequest(for session: Session, refreshing: Bool) -> URLRequest {
        var request = request(for: session)
        request.url = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetUserPrepaidBilling")!
        request.httpBody = Data((refreshing ? #"{"limit":1,"skipBalanceCache":true}"# : #"{"limit":1}"#).utf8)
        return request
    }

    static func prepaidBalance(from body: Data, accountID: String, at now: Date) -> CreditState {
        struct Response: Decodable {
            let billingMode: Mode
            let eligible: Bool?
            let availableCents: String?
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: body) else { return .invalid(keeping: nil) }
        guard response.eligible == true else { return .ineligible }
        guard let cents = CreditDecimal.parse(response.availableCents ?? "0", integer: true), cents <= Decimal(Int64.max) else { return .invalid(keeping: nil) }
        guard cents > 0 else { return .zero }
        return .reading(CreditReading(
            value: .money(Money(amount: cents / 100, currency: "USD")), total: nil, expiresAt: nil,
            accountID: accountID, organizationID: nil, source: .cursorPrepaid, readAt: now
        ))
    }

    private enum Mode: Decodable {
        case onDemand, prepaid
        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let name = try? value.decode(String.self) {
                switch name {
                case "PREPAID_BILLING_MODE_ON_DEMAND": self = .onDemand
                case "PREPAID_BILLING_MODE_PREPAID": self = .prepaid
                default: throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unknown billing mode")
                }
            } else {
                switch try value.decode(Int.self) {
                case 1: self = .onDemand
                case 2: self = .prepaid
                default: throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unknown billing mode")
                }
            }
        }
    }
}
