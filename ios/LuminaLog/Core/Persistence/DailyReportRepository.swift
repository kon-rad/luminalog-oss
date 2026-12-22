import Foundation

protocol DailyReportRepository: AnyObject {
    /// The most recent report generated for `date` ("yyyy-MM-dd"), or nil. A day
    /// can hold several reports; this returns the latest one.
    func report(for date: String) async throws -> DailyInsightsReport?
    /// Up to `limit` reports across all days, most recent first. Pass the id of
    /// the last report already loaded to page further back; nil loads the first page.
    func recentReports(limit: Int, after lastId: String?) async throws -> [DailyInsightsReport]
    /// Persists a freshly generated report under its `id` (`{date}_{millis}`). On
    /// the zero-knowledge path the server returns the card but never stores it (it
    /// has no DEK), so the client owns persistence — this writes the encrypted doc
    /// so the Home feed can read it back. Overwrites if `id` already exists.
    func save(_ report: DailyInsightsReport) async throws
    /// Permanently deletes the report with vault record `id`.
    func deleteReport(id: String) async throws
}
