import Foundation

/// The rows a conversation or thread timeline shows: day dividers, the unread line and messages with their grouping
/// and time labels. Computed once per change of the messages, never per row render.
enum TimelineLayout {
    /// A message joins the one above it when the same person sent it this soon after, as Slack does.
    static let groupingInterval: TimeInterval = 300

    struct Row: Identifiable, Equatable {
        enum Kind: Equatable {
            /// `new` where the unread messages begin with the day, whose line is then theirs too.
            case day(String, new: Bool)
            case unread
            /// Under a thread's root, as Slack sets the root apart from its replies.
            case replies(Int)
            case message(ChatMessage, grouped: Bool, time: String)
            /// Quiet channel system notice (join, invite, leave, removal, rename, topic change).
            case system(ChatMessage, time: String)
        }
        let id: String
        let kind: Kind
    }

    /// A hovered message's time in the gutter, which has room for the hour and minute only, as Slack writes it there.
    static func gutterTime(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        // Asking the format style to omit AM and PM pads the hour: "01:05".
        var time = date.formatted(
            Date.FormatStyle(
                date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone
            )
            .attributed)
        for (field, range) in time.runs[\.dateField] where field == .amPM { time.removeSubrange(range) }
        return String(time.characters).trimmingCharacters(in: .whitespaces)
    }

    /// The tooltip over a message's time, which itself shows only the hour and minute.
    static func fullTime(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        date.formatted(
            Date.FormatStyle(
                date: .complete, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone))
    }

    /// `unreadBoundaryEventID` is the event the "New messages" line goes above; `groups` is false in compact density;
    /// `threadRootEventID` is a thread's root, with `repliesLine` the count on the line under it, nil for none.
    static func rows(
        _ messages: [ChatMessage], unreadBoundaryEventID: String?, groups: Bool, threadRootEventID: String? = nil,
        repliesLine: Int? = nil, sheets: [String: MessageSheet] = [:], now: Date, calendar: Calendar, locale: Locale
    ) -> [Row] {
        let time = Date.FormatStyle(
            date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let day = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).weekday(.wide)
            .month(.wide).day()
        var rows: [Row] = []
        rows.reserveCapacity(messages.count + 4)
        var previous: ChatMessage?
        // The previous message's day; one calendar lookup per day rather than per message.
        var currentDay: DateInterval?
        var dayIDs = Set<String>()
        for message in messages {
            let unread =
                !message.isSystem && unreadBoundaryEventID != nil && message.eventID == unreadBoundaryEventID
            let newDay = currentDay.map { !($0.start <= message.timestamp && message.timestamp < $0.end) } ?? true
            if newDay {
                currentDay = calendar.dateInterval(of: .day, for: message.timestamp)
                let components = calendar.dateComponents([.year, .month, .day], from: message.timestamp)
                let label =
                    calendar.isDate(message.timestamp, inSameDayAs: now)
                    ? "Today"
                    : calendar.date(byAdding: .day, value: -1, to: now).map {
                        calendar.isDate(message.timestamp, inSameDayAs: $0)
                    } == true
                        ? "Yesterday"
                        : message.timestamp.formatted(
                            calendar.isDate(message.timestamp, equalTo: now, toGranularity: .year) ? day : day.year())
                let dayID = "day-\(components.year ?? 0)-\(components.month ?? 0)-\(components.day ?? 0)"
                // Server timestamps can return to a day already shown.
                let id = dayIDs.insert(dayID).inserted ? dayID : "\(dayID)-\(message.id)"
                rows.append(Row(id: unread ? "unread" : id, kind: .day(label, new: unread)))
            }
            if message.isSystem {
                rows.append(Row(id: message.id, kind: .system(message, time: message.timestamp.formatted(time))))
                previous = nil
                continue
            }
            if unread, !newDay { rows.append(Row(id: "unread", kind: .unread)) }
            let grouped =
                groups && !newDay && !unread && (threadRootEventID == nil || previous?.eventID != threadRootEventID)
                // A sheet names its author, and so does the message after it.
                && sheets[message.eventID] == nil
                && previous.map {
                    $0.senderID == message.senderID && sheets[$0.eventID] == nil
                        && abs(message.timestamp.timeIntervalSince($0.timestamp)) < groupingInterval
                } == true
            rows.append(
                Row(id: message.id, kind: .message(message, grouped: grouped, time: message.timestamp.formatted(time))))
            previous = message
            if message.eventID == threadRootEventID, let repliesLine {
                rows.append(Row(id: "replies", kind: .replies(repliesLine)))
            }
        }
        return rows
    }

    /// The rows that show in one grid with the picture above them: spec/photo-groups.json.
    static func photosJoining(_ rows: [Row], failed: (ChatMessage) -> Bool) -> Set<String> {
        var joining = Set<String>()
        var followsPicture = false
        for row in rows {
            guard case .message(let message, let grouped, _) = row.kind, message.standsInGrid, !failed(message) else {
                followsPicture = false
                continue
            }
            if followsPicture, grouped { joining.insert(row.id) }
            followsPicture = true
        }
        return joining
    }
}

extension ChatMessage {
    /// Whether it is nothing but a picture, for the pictures sent with it to join.
    fileprivate var standsInGrid: Bool {
        kind == "m.image" && attachment?.animated == false && !isRedacted && !showsMessageBody && replyToID == nil
    }
}
