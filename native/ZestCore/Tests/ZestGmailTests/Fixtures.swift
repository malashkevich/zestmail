import Foundation

// Gmail API responses written by hand from the documentation (same shape as real responses).

enum Fixture {
    /// users.labels.list: without counters, as in a real response.
    static let labelsList = #"""
    {
      "labels": [
        {"id": "CHAT", "name": "CHAT", "messageListVisibility": "hide", "labelListVisibility": "labelHide", "type": "system"},
        {"id": "SENT", "name": "SENT", "type": "system"},
        {"id": "INBOX", "name": "INBOX", "type": "system"},
        {"id": "IMPORTANT", "name": "IMPORTANT", "messageListVisibility": "hide", "labelListVisibility": "labelShow", "type": "system"},
        {"id": "TRASH", "name": "TRASH", "messageListVisibility": "hide", "labelListVisibility": "labelHide", "type": "system"},
        {"id": "DRAFT", "name": "DRAFT", "type": "system"},
        {"id": "SPAM", "name": "SPAM", "messageListVisibility": "hide", "labelListVisibility": "labelHide", "type": "system"},
        {"id": "CATEGORY_FORUMS", "name": "CATEGORY_FORUMS", "type": "system"},
        {"id": "CATEGORY_PERSONAL", "name": "CATEGORY_PERSONAL", "type": "system"},
        {"id": "STARRED", "name": "STARRED", "type": "system"},
        {"id": "UNREAD", "name": "UNREAD", "type": "system"},
        {"id": "Label_2", "name": "Клиенты/Acme", "messageListVisibility": "show", "labelListVisibility": "labelShow", "type": "user"},
        {"id": "Label_1", "name": "Клиенты", "messageListVisibility": "show", "labelListVisibility": "labelShow", "type": "user"},
        {"id": "Label_3", "name": "Orphan/Child", "type": "user"}
      ]
    }
    """#

    /// users.labels.get: with counters.
    static func label(_ id: String, name: String, type: String, total: Int, unread: Int) -> String {
        #"{"id":"\#(id)","name":"\#(name)","type":"\#(type)","messagesTotal":\#(total),"messagesUnread":\#(unread),"threadsTotal":\#(total),"threadsUnread":\#(unread)}"#
    }

    /// users.messages.get?format=metadata: non-ASCII, encoded words, a name with a comma, a group.
    static let metadataMessage = #"""
    {
      "id": "18c1f0a2b3c4d5e6",
      "threadId": "18c1f0a2b3c4d5e0",
      "labelIds": ["UNREAD", "IMPORTANT", "CATEGORY_PERSONAL", "INBOX", "Label_1"],
      "snippet": "Привет! Посмотри договор &amp; счёт. It&#39;s &quot;urgent&quot; &lt;3 &#x1F600;",
      "sizeEstimate": 48213,
      "historyId": "987654",
      "internalDate": "1734789600000",
      "payload": {
        "partId": "",
        "mimeType": "multipart/mixed",
        "filename": "",
        "headers": [
          {"name": "From", "value": "=?UTF-8?B?0JjQstCw0L0g0J/QtdGC0YDQvtCy?= <ivan@example.ru>"},
          {"name": "To", "value": "\"Doe, John\" <john@example.com>, =?ISO-8859-1?Q?Andr=E9?= <andre@example.fr>, plain@example.org"},
          {"name": "Cc", "value": "Мария Иванова <maria@example.ru>, undisclosed-recipients:;"},
          {"name": "Subject", "value": "=?UTF-8?Q?=D0=94=D0=BE=D0=B3=D0=BE=D0=B2=D0=BE=D1=80?= =?UTF-8?Q?_=E2=84=96_42?="},
          {"name": "Date", "value": "Sat, 21 Dec 2024 14:00:00 +0000"},
          {"name": "Message-Id", "value": "<CAF=abc123@mail.gmail.com>"},
          {"name": "In-Reply-To", "value": "<prev-1@example.ru>"},
          {"name": "References", "value": "<root-0@example.ru>\r\n <prev-1@example.ru>"}
        ],
        "body": {"size": 0}
      }
    }
    """#

    /// A short message for the list: read, starred, in Sent.
    static func shortMessage(id: String, labels: [String] = ["SENT", "STARRED"], date: Int = 1734700000000) -> String {
        let labelList = labels.map { "\"\($0)\"" }.joined(separator: ",")
        return #"""
        {"id":"\#(id)","threadId":"t-\#(id)","labelIds":[\#(labelList)],"snippet":"Note \#(id)","sizeEstimate":1200,
         "internalDate":"\#(date)","payload":{"mimeType":"text/plain","headers":[
           {"name":"From","value":"Owner <owner@example.com>"},{"name":"Subject","value":"Message \#(id)"}]}}
        """#
    }
}
