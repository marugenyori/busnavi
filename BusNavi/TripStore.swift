import Foundation

@MainActor
final class TripStore: ObservableObject {
    @Published var trips: [Trip] = [] { didSet { save() } }
    private let key = "trips.v2"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([Trip].self, from: data) {
            trips = decoded
        } else {
            trips = Trip.defaults
        }
    }
    private func save() {
        if let data = try? JSONEncoder().encode(trips) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
    func add(_ t: Trip) { trips.append(t) }
    func remove(at offsets: IndexSet) { trips.remove(atOffsets: offsets) }
    func move(from: IndexSet, to: Int) { trips.move(fromOffsets: from, toOffset: to) }
    /// 乗る所と降りる所を入れ替える
    func flip(_ t: Trip) {
        guard let i = trips.firstIndex(where: { $0.id == t.id }) else { return }
        trips[i] = Trip(id: t.id, start: t.goal, goal: t.start)
    }
    /// 帰り用に、逆向きの区間を足す
    func addReverse(_ t: Trip) {
        guard !trips.contains(where: { $0.start == t.goal && $0.goal == t.start }) else { return }
        if let i = trips.firstIndex(where: { $0.id == t.id }) { trips.insert(t.reversed, at: i + 1) } else { trips.append(t.reversed) }
    }
}
