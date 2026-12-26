import Foundation
import Testing
@testable import DigUpKit

@Suite struct IndexHoursTests {
    /// A zone with daylight saving time, so the tests mean the same on any machine.
    let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }()

    /// "2026-10-12 23:30" in that zone.
    func at(_ text: String) -> Date {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }

    @Test func hoursAcrossMidnight() {
        let night = IndexHours(start: 22 * 60, end: 6 * 60)
        #expect(night.contains(at("2026-10-12 23:30"), calendar: calendar))
        #expect(night.contains(at("2026-10-13 05:59"), calendar: calendar))
        #expect(!night.contains(at("2026-10-13 06:00"), calendar: calendar))
        #expect(!night.contains(at("2026-10-12 21:59"), calendar: calendar))
        #expect(night.nextChange(after: at("2026-10-12 23:30"), calendar: calendar) == at("2026-10-13 06:00"))
        #expect(night.nextChange(after: at("2026-10-12 12:00"), calendar: calendar) == at("2026-10-12 22:00"))
    }

    @Test func hoursWithinADay() {
        let hours = IndexHours.night   // 01:00–07:00
        #expect(hours.contains(at("2026-10-12 01:00"), calendar: calendar))
        #expect(!hours.contains(at("2026-10-12 07:00"), calendar: calendar))
        #expect(hours.nextChange(after: at("2026-10-12 08:00"), calendar: calendar) == at("2026-10-13 01:00"))
        #expect(hours.nextChange(after: at("2026-10-12 00:59"), calendar: calendar) == at("2026-10-12 01:00"))
        #expect(hours.nextChange(after: at("2026-10-12 03:00"), calendar: calendar) == at("2026-10-12 07:00"))
    }

    @Test func theSameStartAndEndMeanAllDay() {
        let all = IndexHours(start: 120, end: 120)
        #expect(all.contains(at("2026-10-12 15:00"), calendar: calendar))
        #expect(all.nextChange(after: at("2026-10-12 15:00"), calendar: calendar) == nil)
    }

    @Test func aStartTheClockSkipsComesAtTheNextTimeThatExists() {
        // Berlin's clocks went from 02:00 to 03:00 on 2026-03-29: 02:30 never came that night.
        let hours = IndexHours(start: 150, end: 300)   // 02:30–05:00
        #expect(hours.nextChange(after: at("2026-03-29 01:00"), calendar: calendar) == at("2026-03-29 03:00"))
    }

    @Test func dstFallBackRepeatedHourTransitionsAreNotMissed() {
        // Europe/Berlin falls back on 2026-10-25: 02:59:59 CEST (+02:00) → 02:00:00 CET (+01:00).
        // 2026-10-25T00:00:00Z = 02:00 CEST; 2026-10-25T01:00:00Z = 02:00 CET (the transition).
        let formatter = ISO8601DateFormatter()
        let first0210 = formatter.date(from: "2026-10-25T00:10:00Z")!   // 02:10 CEST
        let first0230 = formatter.date(from: "2026-10-25T00:30:00Z")!   // 02:30 CEST
        let first0245 = formatter.date(from: "2026-10-25T00:45:00Z")!   // 02:45 CEST
        let fallBack  = formatter.date(from: "2026-10-25T01:00:00Z")!   // 02:00 CET (transition)
        let second0210 = formatter.date(from: "2026-10-25T01:10:00Z")!  // 02:10 CET
        let second0230 = formatter.date(from: "2026-10-25T01:30:00Z")!  // 02:30 CET

        let hours = IndexHours(start: 150, end: 300)   // 02:30–05:00
        #expect(!hours.contains(first0210, calendar: calendar))
        #expect(hours.nextChange(after: first0210, calendar: calendar) == first0230)

        // At 02:45 CEST we are inside 02:30–05:00, and 15 min later at 02:00 CET we drop back outside.
        #expect(hours.contains(first0245, calendar: calendar))
        #expect(!hours.contains(fallBack, calendar: calendar))
        #expect(hours.nextChange(after: first0245, calendar: calendar) == fallBack)

        // At 02:10 CET (second occurrence before 02:30) the next start is 02:30 CET (20 min later, not +24h).
        #expect(!hours.contains(second0210, calendar: calendar))
        #expect(hours.nextChange(after: second0210, calendar: calendar) == second0230)

        // Overnight window ending at 02:30: at 02:45 CEST we are outside, and at 02:00 CET we re-enter.
        let overnight = IndexHours(start: 22 * 60, end: 150)   // 22:00–02:30
        #expect(!overnight.contains(first0245, calendar: calendar))
        #expect(overnight.contains(fallBack, calendar: calendar))
        #expect(overnight.nextChange(after: first0245, calendar: calendar) == fallBack)
    }
}
