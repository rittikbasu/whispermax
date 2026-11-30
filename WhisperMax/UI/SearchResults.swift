import Foundation

struct SearchResults {
    struct Request: Equatable {
        let query: String
        let revision: Int
        let calendar: Calendar
    }

    let request: Request
    let hits: [Library.SearchHit]
    let dayStarts: [Date: Int]

    init(request: Request, hits: [Library.SearchHit]) {
        self.request = request
        self.hits = hits
        var starts: [Date: Int] = [:]
        var day = Date.distantFuture
        for (index, hit) in hits.enumerated() where hit.date < day {
            day = request.calendar.startOfDay(for: hit.date)
            starts[day] = index
        }
        dayStarts = starts
    }
}
