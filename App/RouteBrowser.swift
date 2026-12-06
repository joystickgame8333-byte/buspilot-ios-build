import SwiftUI

struct RouteSearch: View {
    let routes: [BusRoute]
    @Binding var favorites: String
    let select: (BusRoute) -> Void
    @State private var query = ""

    private var favoriteIDs: Set<String> { Set(favorites.split(separator: ",").map(String.init)) }

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("מספר קו", text: $query)
                    .keyboardType(.numberPad)
                    .accessibilityIdentifier("route-query")
            }
            .padding(14)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
            let results = routes.filter { $0.matches(query: query) }
            if !results.isEmpty {
                let pinned = results.filter { favoriteIDs.contains($0.id) }
                let unpinned = results.filter { !favoriteIDs.contains($0.id) }
                ScrollView {
                    LazyVStack(spacing: 12) {
                        if !pinned.isEmpty {
                            Text("מועדפים").font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                            ForEach(pinned) { route in resultCard(route) }
                        }
                        ForEach(unpinned.filter { $0.catalogGroup == nil }) { route in resultCard(route) }
                        let groups = Dictionary(grouping: unpinned.compactMap { route in
                            route.catalogGroup == nil ? nil : route
                        }, by: { $0.catalogGroup ?? "" })
                        ForEach(groups.keys.sorted(), id: \.self) { title in
                            Text(title)
                                .font(.headline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityAddTraits(.isHeader)
                            ForEach((groups[title] ?? []).sorted {
                                ($0.number, $0.destination, $0.variant ?? 0) < ($1.number, $1.destination, $1.variant ?? 0)
                            }) { route in
                                resultCard(route)
                            }
                        }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
            } else {
                ContentUnavailableView(routes.isEmpty ? "נתוני הקווים אינם זמינים" : "לא נמצאו קווים",
                                       systemImage: "bus")
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .navigationTitle("קווי אוטובוס")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func resultCard(_ route: BusRoute) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 12) {
                LineBadge(number: route.number)
                VStack(alignment: .leading, spacing: 4) {
                    Text("לכיוון \(route.destination)").font(.headline)
                    Text(route.agency).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    var ids = favoriteIDs
                    if ids.remove(route.id) == nil { ids.insert(route.id) }
                    favorites = ids.sorted().joined(separator: ",")
                } label: {
                    Image(systemName: favoriteIDs.contains(route.id) ? "star.fill" : "star")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(favoriteIDs.contains(route.id) ? "הסרה ממועדפים" : "הוספה למועדפים")
            }
            if let index = route.variant, let total = route.variantCount, total > 1 {
                Text("חלופה רשמית \(index) מתוך \(total)").font(.caption)
            }
            RouteSummary(route: route)
            Button { select(route) } label: {
                Label("הצגת מסלול", systemImage: "map.fill")
                    .frame(maxWidth: .infinity, minHeight: 46)
            }
            .buttonStyle(PrimaryButton())
            .accessibilityIdentifier("show-route-\(route.id)")
        }
        .padding(15)
        .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 20))
    }
}

struct RouteSummary: View {
    let route: BusRoute
    var body: some View {
        HStack(alignment: .center, spacing: 9) {
            VStack(alignment: .leading, spacing: 7) {
                Label {
                    Text(route.stops.first?.name ?? "").lineLimit(1)
                } icon: {
                    Image(systemName: "circle").foregroundStyle(Palette.teal)
                }
                Label {
                    Text(route.stops.last?.name ?? "").lineLimit(1)
                } icon: {
                    Image(systemName: "flag.checkered").foregroundStyle(Palette.teal)
                }
            }
            .font(.subheadline.weight(.semibold))
            Spacer(minLength: 4)
            if let length = route.lengthMeters {
                Text("\((length / 1000).formatted(.number.precision(.fractionLength(1)))) ק״מ").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityIdentifier("route-length")
            }
            VStack(spacing: 3) {
                Text(route.stops.count, format: .number)
                    .font(.system(.title3, design: .rounded, weight: .heavy))
                    .monospacedDigit()
                Text("תחנות").font(.caption2).foregroundStyle(.secondary)
            }
            .frame(width: 48, height: 47)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 11))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("stop-count")
        }
    }
}

struct StationList: View {
    let route: BusRoute
    let visited: Int

    var body: some View {
        List(route.stops) { stop in
            NavigationLink {
                StationDetail(stop: stop, visited: stop.sequence <= visited)
            } label: {
                HStack(spacing: 13) {
                    Text(stop.sequence, format: .number)
                        .font(.system(.subheadline, design: .rounded, weight: .bold))
                        .foregroundStyle(stop.sequence <= visited ? Color.secondary : Color.white)
                        .frame(width: 34, height: 34)
                        .background(stop.sequence <= visited ? Color.secondary.opacity(0.15) : Palette.teal,
                                    in: Circle())
                    VStack(alignment: .leading, spacing: 4) {
                        Text(stop.name).font(.subheadline.weight(.semibold))
                        Text("מספר תחנה \(stop.code)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if stop.sequence <= visited {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.teal)
                    }
                }
            }
            .accessibilityIdentifier("stop-\(stop.sequence)")
        }
        .navigationTitle("תחנות קו \(route.number)")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct StationDetail: View {
    let stop: Stop
    let visited: Bool
    var body: some View {
        List {
            Section {
                Text(stop.name).font(.headline)
                LabeledContent("מספר תחנה", value: stop.code)
                    .accessibilityLabel("מספר תחנה")
                    .accessibilityValue(stop.code)
                    .accessibilityIdentifier("stop-code")
                LabeledContent("מיקום התחנה בסדר הנסיעה", value: String(stop.sequence))
                if visited { Label("עברנו בתחנה", systemImage: "checkmark.circle.fill") }
            }
        }
        .navigationTitle("פרטי תחנה")
        .navigationBarTitleDisplayMode(.inline)
    }
}
