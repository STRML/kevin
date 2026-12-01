import SwiftUI

struct SwarmRoomsEntry: View {
    let client: SwarmRoomsClient
    @State private var isAvailable = false
    @State private var isPresented = false

    var body: some View {
        ZStack {
            Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            if isAvailable {
                Button {
                    isPresented = true
                } label: {
                    Label("Swarm Rooms", systemImage: "person.3")
                }
            }
        }
        .task {
            do {
                isAvailable = try await client.rooms() != nil
            } catch is SwarmRoomsError {
                if !Task.isCancelled { isAvailable = true }
            } catch {
                if !Task.isCancelled { isAvailable = false }
            }
        }
        .sheet(isPresented: $isPresented) {
            NavigationStack {
                SwarmRoomsList(client: client)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { isPresented = false }
                        }
                    }
            }
        }
    }
}

private struct SwarmRoomsList: View {
    let client: SwarmRoomsClient
    @State private var rooms: [SwarmRoom]?
    @State private var error: String?

    var body: some View {
        List {
            if let error {
                Text(verbatim: error).foregroundStyle(.errorInk)
            }
            if let rooms, rooms.isEmpty {
                ContentUnavailableView("No Swarm Rooms", systemImage: "person.3")
            }
            ForEach(rooms ?? []) { room in
                NavigationLink {
                    SwarmRoomTimeline(client: client, room: room)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: room.displayName)
                        Text("\(room.present) online")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if rooms == nil && error == nil {
                ProgressView()
            }
        }
        .navigationTitle("Swarm Rooms")
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        do {
            let result = try await client.rooms()
            guard !Task.isCancelled else { return }
            rooms = result
            error = result == nil ? String(localized: "Swarm is unavailable on this Host.") : nil
        } catch {
            guard !Task.isCancelled else { return }
            self.error = (error as? SwarmRoomsError)?.errorDescription ?? String(localized: "Could not load Swarm rooms.")
        }
    }
}

private struct SwarmRoomTimeline: View {
    let client: SwarmRoomsClient
    let room: SwarmRoom
    @State private var messages: [SwarmRoomMessage] = []
    @State private var watchError: String?
    @State private var watchID = UUID()
    @State private var showsRoster = false
    @State private var recipients = ""
    @State private var draft = ""
    @State private var isSending = false
    @State private var sendError: String?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if messages.isEmpty, watchError == nil {
                    Text("Waiting for messages…").foregroundStyle(.secondary)
                }
                ForEach(messages) { message in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: message.sender).font(.headline)
                        Text("To \(message.recipients)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(verbatim: message.body)
                    }
                    Divider()
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            composer.background(.regularMaterial)
        }
        .navigationTitle(Text(verbatim: room.displayName))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Roster", systemImage: "person.2") { showsRoster = true }
            }
        }
        .task(id: watchID) { await watch() }
        .sheet(isPresented: $showsRoster) {
            NavigationStack {
                SwarmRoomRoster(client: client, room: room.id)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showsRoster = false }
                        }
                    }
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let watchError {
                HStack {
                    Text(verbatim: watchError).foregroundStyle(.errorInk)
                    Spacer()
                    Button("Reconnect") { watchID = UUID() }
                }
                .font(.subheadline)
            }
            if let sendError {
                Text(verbatim: sendError).font(.subheadline).foregroundStyle(.errorInk)
            }
            TextField("Recipients (e.g. @agent)", text: $recipients)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .disabled(isSending)
            HStack(alignment: .bottom) {
                TextField("Message", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .disabled(isSending)
                Button("Send") { Task { await send() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSending || recipients.isEmpty || draft.isEmpty)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding()
    }

    private func watch() async {
        watchError = nil
        do {
            try await client.watch(room: room.id) { message in await append(message) }
        } catch {
            guard !Task.isCancelled else { return }
            watchError = (error as? SwarmRoomsError)?.errorDescription
                ?? String(localized: "Could not watch this room.")
        }
    }

    private func append(_ message: SwarmRoomMessage) {
        guard !Task.isCancelled, !messages.contains(where: { $0.id == message.id }) else { return }
        messages.append(message)
        if messages.count > SwarmRoomsClient.timelineLimit { messages.removeFirst() }
    }

    private func send() async {
        guard !isSending, !draft.isEmpty, !recipients.isEmpty else { return }
        isSending = true
        sendError = nil
        defer { isSending = false }
        do {
            try await client.post(room: room.id, recipients: recipients, body: draft)
            draft = ""
        } catch {
            sendError = (error as? SwarmRoomsError)?.errorDescription ?? String(localized: "Could not send the message.")
        }
    }
}

private struct SwarmRoomRoster: View {
    let client: SwarmRoomsClient
    let room: String
    @State private var members: [SwarmRoomMember]?
    @State private var error: String?

    var body: some View {
        List {
            if let error {
                Text(verbatim: error).foregroundStyle(.errorInk)
            }
            if let members, members.isEmpty {
                ContentUnavailableView("No Members", systemImage: "person.2")
            }
            ForEach(members ?? []) { member in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: member.id).font(.headline)
                    state(for: member).font(.subheadline).foregroundStyle(.secondary)
                    if let doing = member.doing, !doing.isEmpty {
                        Text(verbatim: doing).font(.subheadline)
                    }
                }
            }
            if members == nil && error == nil { ProgressView() }
        }
        .navigationTitle("Roster")
        .task { await load() }
        .refreshable { await load() }
    }

    private func state(for member: SwarmRoomMember) -> Text {
        guard member.present else { return Text("Offline") }
        switch member.state {
        case "working": return Text("Working")
        case "waiting": return Text("Waiting")
        case "retired": return Text("Retired")
        case let state? where !state.isEmpty: return Text(verbatim: state)
        default: return Text("Online")
        }
    }

    private func load() async {
        do {
            let result = try await client.roster(room: room)
            guard !Task.isCancelled else { return }
            members = result
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            self.error = (error as? SwarmRoomsError)?.errorDescription ?? String(localized: "Could not load the roster.")
        }
    }
}
