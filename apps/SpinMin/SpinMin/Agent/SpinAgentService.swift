import Foundation
import MinAppKit
import SwiftData

@MainActor
final class SpinAgentService {
    static let shared = SpinAgentService()

    private struct RideUndo: Codable {
        let rideId: String
    }

    func bikes(context: ModelContext, query: String? = nil) throws -> [BikeConfiguration] {
        var items = try context.fetch(FetchDescriptor<BikeConfiguration>())
        if let query, !query.isEmpty {
            items = items.filter { $0.name.localizedCaseInsensitiveContains(query) }
        }
        return items
    }

    func rides(context: ModelContext, limit: Int = 20) throws -> [RideLog] {
        var descriptor = FetchDescriptor<RideLog>(sortBy: [SortDescriptor(\.rideDate, order: .reverse)])
        descriptor.fetchLimit = limit
        return try context.fetch(descriptor)
    }

    func logRide(context: ModelContext, distanceKm: Double, date: Date?, bikeId: String?, notes: String?) throws -> RideLog {
        let bike = try bikes(context: context).first(where: { bikeId != nil && $0.id.uuidString == bikeId })
        let ride = RideLogger.log(
            context: context,
            date: date ?? Date(),
            distanceKm: distanceKm,
            name: notes?.isEmpty == false ? notes! : "Agent ride",
            notes: notes ?? "",
            bike: bike
        )
        try context.save()
        AgentJournal.shared.recordWrite(
            connectionId: "on-device",
            app: .spin,
            tool: "log_ride",
            summary: "Logged \(distanceKm) km ride",
            payload: RideUndo(rideId: ride.id.uuidString)
        )
        return ride
    }

    func exportLibraryJSON(context: ModelContext) throws -> Data {
        let bikes = try bikes(context: context)
        let rides = try context.fetch(FetchDescriptor<RideLog>(sortBy: [SortDescriptor(\.rideDate, order: .reverse)]))
        let formatter = ISO8601DateFormatter()
        let bikeRows: [[String: Any]] = bikes.map { bike in
            var row: [String: Any] = [
                "id": bike.id.uuidString,
                "name": bike.name,
                "bikeType": String(describing: bike.bikeType),
                "tireWidthMM": bike.tireWidthMM,
                "notes": bike.notes
            ]
            if let bikeWeightKg = bike.bikeWeightKg {
                row["bikeWeightKg"] = bikeWeightKg
            }
            return row
        }
        let rideRows: [[String: Any]] = rides.map { ride in
            var row: [String: Any] = [
                "id": ride.id.uuidString,
                "distanceKm": ride.distanceKm,
                "date": formatter.string(from: ride.rideDate),
                "notes": ride.notes
            ]
            if let bikeId = ride.bikeConfiguration?.id.uuidString {
                row["bikeId"] = bikeId
            }
            return row
        }
        let payload: [String: Any] = [
            "bikes": bikeRows,
            "rides": rideRows
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
    }

    func undoLastAgentWrite(context: ModelContext) throws -> String {
        guard let record = AgentJournal.shared.latestUsable(app: .spin) else {
            throw AgentKitError.nothingToUndo
        }
        let payload = try AgentJournal.shared.decodePayload(record, as: RideUndo.self)
        let rides = try context.fetch(FetchDescriptor<RideLog>())
        if let ride = rides.first(where: { $0.id.uuidString == payload.rideId }) {
            context.delete(ride)
            try context.save()
        }
        _ = try AgentJournal.shared.markUndone(id: record.id)
        return "Undid \(record.summary)"
    }
}

@MainActor
final class SpinAgentExportAdapter: AgentLibraryExporting {
    let context: ModelContext

    init(context: ModelContext) {
        self.context = context
    }

    func exportLibraryJSON() throws -> Data {
        try SpinAgentService.shared.exportLibraryJSON(context: context)
    }

    func undoLastAgentWrite() throws -> String {
        try SpinAgentService.shared.undoLastAgentWrite(context: context)
    }
}
