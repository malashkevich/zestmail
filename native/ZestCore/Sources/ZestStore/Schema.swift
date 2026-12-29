import GRDB

/// Database migrations. A released migration is never changed, only the next one is added.
enum Schema {
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in try db.execute(sql: v1) }
        migrator.registerMigration("v2-drafts") { db in try db.execute(sql: v2) }
        migrator.registerMigration("v3-smart-inbox") { db in try db.execute(sql: v3) }
        migrator.registerMigration("v4-crm") { db in try db.execute(sql: v4) }
        migrator.registerMigration("v5-calendar") { db in try db.execute(sql: v5) }
        migrator.registerMigration("v6-calendar-writes") { db in try db.execute(sql: v6) }
        migrator.registerMigration("v7-calendar-copies") { db in try db.execute(sql: v7) }
        migrator.registerMigration("v8-invitations") { db in try db.execute(sql: v8) }
        migrator.registerMigration("v9-reminders") { db in try db.execute(sql: v9) }
        migrator.registerMigration("v11-contacts") { db in try db.execute(sql: v11) }
        migrator.registerMigration("v12-unsubscribe") { db in try db.execute(sql: v12) }
        migrator.registerMigration("v13-scheduler") { db in try db.execute(sql: v13) }
        migrator.registerMigration("v14-screening") { db in try db.execute(sql: v14) }
        migrator.registerMigration("v15-people") { db in try db.execute(sql: v15) }
        migrator.registerMigration("v16-splits") { db in try db.execute(sql: v16) }
        migrator.registerMigration("v17-categories") { db in try db.execute(sql: v17) }
        migrator.registerMigration("v18-profile") { db in try db.execute(sql: v18) }
        migrator.registerMigration("v19-address-names") { db in try db.execute(sql: v19) }
        return migrator
    }

    // There are deliberately no WITHOUT ROWID tables here: SQLite does not report changes in them, and
    // ValueObservation would not see them.
    private static let v1 = """
    CREATE TABLE account (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        kind TEXT NOT NULL,
        email TEXT NOT NULL,
        display_name TEXT,
        backend_config BLOB,
        -- Backend properties that the local prediction of actions and threads depend on.
        container_kind TEXT NOT NULL DEFAULT 'folders',
        server_threads INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        UNIQUE (kind, email)
    );

    CREATE TABLE mailbox (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        remote_id TEXT NOT NULL,
        kind TEXT NOT NULL,
        role TEXT,
        name TEXT NOT NULL,
        parent_id INTEGER REFERENCES mailbox(id) ON DELETE SET NULL,
        position INTEGER NOT NULL DEFAULT 0,
        -- The latest numbers from the server; NULL means it does not provide them and we count ourselves.
        server_unread INTEGER,
        server_total INTEGER,
        -- What the interface shows.
        unread_count INTEGER NOT NULL DEFAULT 0,
        total_count INTEGER NOT NULL DEFAULT 0,
        UNIQUE (account_id, remote_id)
    );
    CREATE INDEX mailbox_parent ON mailbox(parent_id);

    CREATE TABLE mailbox_paging (
        mailbox_id INTEGER PRIMARY KEY REFERENCES mailbox(id) ON DELETE CASCADE,
        first_page_loaded INTEGER NOT NULL DEFAULT 0,
        next_token TEXT,
        reached_end INTEGER NOT NULL DEFAULT 0
    );

    CREATE TABLE thread (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        remote_id TEXT,
        subject TEXT NOT NULL DEFAULT '',
        last_date INTEGER NOT NULL,
        message_count INTEGER NOT NULL DEFAULT 0,
        UNIQUE (account_id, remote_id)
    );

    -- Which Message-IDs the thread mentions, including messages missing from the database.
    CREATE TABLE thread_reference (
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        rfc_id TEXT NOT NULL,
        thread_id INTEGER NOT NULL REFERENCES thread(id) ON DELETE CASCADE,
        PRIMARY KEY (account_id, rfc_id)
    );
    CREATE INDEX thread_reference_thread ON thread_reference(thread_id);

    CREATE TABLE message (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        -- NULL means the message has moved and the new server id is not known yet.
        remote_id TEXT,
        thread_id INTEGER REFERENCES thread(id) ON DELETE SET NULL,
        rfc_message_id TEXT,
        in_reply_to TEXT,
        refs TEXT NOT NULL DEFAULT '[]',
        from_json TEXT NOT NULL DEFAULT '[]',
        to_json TEXT NOT NULL DEFAULT '[]',
        cc_json TEXT NOT NULL DEFAULT '[]',
        subject TEXT NOT NULL DEFAULT '',
        preview TEXT NOT NULL DEFAULT '',
        date INTEGER NOT NULL,
        size INTEGER,
        is_read INTEGER NOT NULL DEFAULT 1,
        is_flagged INTEGER NOT NULL DEFAULT 0,
        is_answered INTEGER NOT NULL DEFAULT 0,
        is_draft INTEGER NOT NULL DEFAULT 0,
        has_attachments INTEGER NOT NULL DEFAULT 0,
        body_state TEXT NOT NULL DEFAULT 'none',
        discovered_at INTEGER NOT NULL,
        -- Stitching moves (folder mode), see HeaderWriter.
        detached_at INTEGER,
        unresolved_at INTEGER,
        twin_of INTEGER REFERENCES message(id) ON DELETE SET NULL,
        UNIQUE (account_id, remote_id)
    );
    CREATE INDEX message_rfc ON message(account_id, rfc_message_id);
    CREATE INDEX message_thread ON message(thread_id, date);
    CREATE INDEX message_twin ON message(twin_of) WHERE twin_of IS NOT NULL;
    CREATE INDEX message_detached ON message(detached_at) WHERE detached_at IS NOT NULL;
    CREATE INDEX message_unresolved ON message(unresolved_at) WHERE unresolved_at IS NOT NULL;

    -- date and is_unread repeat message: the list and counters are read from one index.
    CREATE TABLE message_mailbox (
        message_id INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
        mailbox_id INTEGER NOT NULL REFERENCES mailbox(id) ON DELETE CASCADE,
        remote_key TEXT,
        date INTEGER NOT NULL,
        is_unread INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (message_id, mailbox_id)
    );
    CREATE INDEX message_mailbox_list ON message_mailbox(mailbox_id, date DESC, message_id DESC);
    CREATE INDEX message_mailbox_unread ON message_mailbox(mailbox_id) WHERE is_unread = 1;

    -- The last known state of the message on the server. The row exists only while the message
    -- has unfinished actions: message and message_mailbox then show the prediction.
    CREATE TABLE server_state (
        message_id INTEGER PRIMARY KEY REFERENCES message(id) ON DELETE CASCADE,
        state_json TEXT NOT NULL
    );

    -- Server ids that no longer exist (folder mode): a late response must not bring the message back.
    CREATE TABLE retired_remote_id (
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        remote_id TEXT NOT NULL,
        retired_at INTEGER NOT NULL,
        PRIMARY KEY (account_id, remote_id)
    );

    CREATE TABLE body (
        message_id INTEGER PRIMARY KEY REFERENCES message(id) ON DELETE CASCADE,
        html TEXT,
        text TEXT,
        -- Text for search if it differs from text (an HTML-only message).
        search_text TEXT,
        -- Paths are relative to the database's files directory.
        directory TEXT NOT NULL,
        raw_path TEXT NOT NULL,
        fetched_at INTEGER NOT NULL
    );

    CREATE TABLE attachment (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        message_id INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
        part_id TEXT NOT NULL,
        filename TEXT NOT NULL,
        mime TEXT NOT NULL,
        size INTEGER NOT NULL,
        content_id TEXT,
        is_inline INTEGER NOT NULL DEFAULT 0,
        path TEXT NOT NULL
    );
    CREATE INDEX attachment_message ON attachment(message_id);

    -- scope: 'account' or 'mailbox:<local id>'.
    CREATE TABLE sync_state (
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        scope TEXT NOT NULL,
        mailbox_id INTEGER REFERENCES mailbox(id) ON DELETE CASCADE,
        cursor BLOB NOT NULL,
        updated_at INTEGER NOT NULL,
        PRIMARY KEY (account_id, scope)
    );
    CREATE INDEX sync_state_mailbox ON sync_state(mailbox_id);

    -- One row is one action on one message. state: queued, sending, confirmed, failed.
    CREATE TABLE pending_action (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        message_id INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
        mutation_json TEXT NOT NULL,
        state TEXT NOT NULL DEFAULT 'queued',
        attempts INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        failure_code TEXT,
        failure_message TEXT
    );
    CREATE INDEX pending_action_message ON pending_action(message_id, id);
    CREATE INDEX pending_action_state ON pending_action(account_id, state, id);

    -- Outgoing messages. Sending is not idempotent: if the server's response was lost, NEVER repeat it blindly,
    -- the recipient may see the message twice. After an unknown outcome, first look for a message with this
    -- Message-ID in Sent, and send again only if it is not there.
    CREATE TABLE outbox (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        rfc822_path TEXT NOT NULL,
        rfc_message_id TEXT NOT NULL,
        -- queued, sending, unknown (the outcome is unknown, a check is needed), sent, failed.
        state TEXT NOT NULL,
        send_after INTEGER,
        error TEXT,
        created_at INTEGER NOT NULL
    );
    CREATE INDEX outbox_account ON outbox(account_id, state);

    -- All columns contain normalized text (Store.TextNormalizer) and are written only by Store code;
    -- the original text is in message and body, and the index can be rebuilt from it.
    CREATE VIRTUAL TABLE message_fts USING fts5(
        subject, participants, preview, body_text,
        tokenize = "unicode61 remove_diacritics 2", prefix = '2 3'
    );
    CREATE TRIGGER message_fts_delete AFTER DELETE ON message BEGIN
        DELETE FROM message_fts WHERE rowid = old.id;
    END;

    -- Directories to delete. Files are erased after the transaction commits, or, if the app
    -- crashed before that, the next time the database is opened.
    CREATE TABLE file_garbage (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        directory TEXT NOT NULL
    );
    CREATE TRIGGER body_delete_files AFTER DELETE ON body BEGIN
        INSERT INTO file_garbage(directory) VALUES (old.directory);
    END;
    CREATE TRIGGER body_replace_files AFTER UPDATE OF directory ON body
    WHEN old.directory <> new.directory BEGIN
        INSERT INTO file_garbage(directory) VALUES (old.directory);
    END;
    """

    // Drafts and outgoing messages, see StoreDrafts.
    private static let v2 = """
    CREATE TABLE draft (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        content_json TEXT NOT NULL,
        -- The directory of the attachments and the built message.
        directory TEXT NOT NULL,
        -- The version in the drafts folder on the server.
        remote_id TEXT,
        -- Open in a window: not saved to the server.
        is_open INTEGER NOT NULL DEFAULT 1,
        -- Has edits the server does not have.
        is_dirty INTEGER NOT NULL DEFAULT 0,
        -- Sent or discarded: the version on the server still has to be deleted.
        is_finished INTEGER NOT NULL DEFAULT 0,
        revision INTEGER NOT NULL DEFAULT 0,
        -- The server did not accept the draft; retry after the next edit.
        push_error TEXT,
        updated_at INTEGER NOT NULL
    );
    CREATE INDEX draft_account ON draft(account_id);

    CREATE TABLE draft_attachment (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        draft_id INTEGER NOT NULL REFERENCES draft(id) ON DELETE CASCADE,
        filename TEXT NOT NULL,
        mime TEXT NOT NULL,
        size INTEGER NOT NULL,
        path TEXT NOT NULL
    );
    CREATE INDEX draft_attachment_draft ON draft_attachment(draft_id);

    CREATE TRIGGER draft_delete_files AFTER DELETE ON draft BEGIN
        INSERT INTO file_garbage(directory) VALUES (old.directory);
    END;

    -- Nothing wrote to outbox before this migration.
    ALTER TABLE outbox ADD COLUMN draft_id INTEGER REFERENCES draft(id) ON DELETE CASCADE;
    ALTER TABLE outbox ADD COLUMN thread_remote_id TEXT;
    ALTER TABLE outbox ADD COLUMN attempts INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE outbox ADD COLUMN attempted_at INTEGER;
    CREATE UNIQUE INDEX outbox_draft ON outbox(draft_id);
    """

    // Smart Inbox (see StoreInbox) and the boundary of the loaded part of the list.
    private static let v3 = """
    ALTER TABLE account ADD COLUMN inbox_mode TEXT NOT NULL DEFAULT 'smart';

    -- Addresses are in lowercase everywhere.
    CREATE TABLE inbox_vip (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        email TEXT NOT NULL,
        UNIQUE (account_id, email)
    );

    -- Manual importance. It refers to Message-ID, not to the message row: a rebuild deletes rows,
    -- but the user's decision must stay. For messages without a Message-ID, 'remote:<id on the server>'.
    CREATE TABLE inbox_mark (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        message_key TEXT NOT NULL,
        is_important INTEGER NOT NULL,
        UNIQUE (account_id, message_key)
    );

    -- Who the user wrote to personally (not in copy). Survives deletion of the messages themselves.
    CREATE TABLE written_to (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        email TEXT NOT NULL,
        UNIQUE (account_id, email)
    );
    INSERT OR IGNORE INTO written_to (account_id, email)
    SELECT m.account_id, lower(trim(json_extract(r.value, '$.email')))
    FROM message m JOIN account a ON a.id = m.account_id, json_each(m.to_json) r
    WHERE m.is_draft = 0 AND trim(json_extract(r.value, '$.email')) <> '' AND (
        EXISTS (SELECT 1 FROM json_each(m.from_json) WHERE lower(trim(json_extract(value, '$.email'))) = lower(trim(a.email)))
        OR EXISTS (SELECT 1 FROM message_mailbox mm JOIN mailbox b ON b.id = mm.mailbox_id
                   WHERE mm.message_id = m.id AND b.role = 'sent'));

    -- Down to which date the container's list is loaded without gaps. Older messages get into the database
    -- through search and changes; the list shows them once scrolling gets there. NULL: the boundary is unknown.
    ALTER TABLE mailbox_paging ADD COLUMN loaded_until INTEGER;
    UPDATE mailbox_paging SET loaded_until =
        (SELECT MIN(date) FROM message_mailbox WHERE mailbox_id = mailbox_paging.mailbox_id);
    """

    // Messages known to be in the CRM, see StoreCrm. Keyed by Message-ID: a rebuild deletes message rows.
    private static let v4 = """
    CREATE TABLE crm_logged (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        message_key TEXT NOT NULL,
        record_id TEXT NOT NULL,
        UNIQUE (account_id, message_key)
    );
    """

    // Calendars and their events, see StoreCalendar. An event row is a single event, the master of a series
    // (recurrence_json is set) or an exception of a series (master_remote_id is set).
    private static let v5 = """
    CREATE TABLE calendar (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        remote_id TEXT NOT NULL,
        name TEXT NOT NULL,
        -- The server's color and the one the user picked here; the second wins.
        color TEXT,
        custom_color TEXT,
        is_primary INTEGER NOT NULL DEFAULT 0,
        can_edit INTEGER NOT NULL DEFAULT 0,
        -- Local: whether its events are on the grid.
        is_visible INTEGER NOT NULL DEFAULT 1,
        time_zone TEXT,
        position INTEGER NOT NULL DEFAULT 0,
        -- NULL: the events have not been loaded yet, or have to be loaded again.
        cursor BLOB,
        UNIQUE (account_id, remote_id)
    );

    -- Times are in milliseconds. An all-day event keeps the UTC midnights of its first day and of the day after
    -- its last one, and has no time zone.
    CREATE TABLE calendar_event (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        calendar_id INTEGER NOT NULL REFERENCES calendar(id) ON DELETE CASCADE,
        remote_id TEXT NOT NULL,
        title TEXT NOT NULL DEFAULT '',
        location TEXT,
        notes TEXT,
        is_all_day INTEGER NOT NULL,
        start_at INTEGER NOT NULL,
        end_at INTEGER NOT NULL,
        time_zone TEXT,
        recurrence_json TEXT,
        master_remote_id TEXT,
        -- For an exception: the start of the occurrence it replaces, in the same form as start_at.
        original_start INTEGER,
        -- confirmed, tentative, cancelled. Only an exception can be cancelled: the series skips that occurrence.
        status TEXT NOT NULL DEFAULT 'confirmed',
        my_response TEXT,
        organizer_json TEXT,
        attendees_json TEXT NOT NULL DEFAULT '[]',
        conference_url TEXT,
        web_url TEXT,
        is_transparent INTEGER NOT NULL DEFAULT 0,
        updated_at INTEGER,
        UNIQUE (calendar_id, remote_id)
    );
    CREATE INDEX calendar_event_time ON calendar_event(calendar_id, start_at);
    CREATE INDEX calendar_event_master ON calendar_event(calendar_id, master_remote_id);
    """

    private static let v6 = """
    -- Changes the server has not confirmed yet, sent in the order of id.
    CREATE TABLE calendar_write (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        calendar_id INTEGER NOT NULL REFERENCES calendar(id) ON DELETE CASCADE,
        -- The single event or the master of the series the write belongs to.
        root_remote_id TEXT NOT NULL,
        -- One edit of the user can take several writes.
        group_id TEXT NOT NULL,
        -- create, update, delete, undo: what the user did, for the message about a failure.
        kind TEXT NOT NULL,
        write_json TEXT NOT NULL,
        -- What to send if the server refuses this write after it has accepted the earlier ones of the group.
        fallback_json TEXT NOT NULL DEFAULT '[]',
        -- The request may have reached the server.
        may_have_run INTEGER NOT NULL DEFAULT 0,
        -- Server failures so far. No network does not count.
        attempts INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
    );
    CREATE INDEX calendar_write_root ON calendar_write(calendar_id, root_remote_id);
    CREATE INDEX calendar_write_group ON calendar_write(group_id);

    -- The event or series as the server has it, kept while it has unconfirmed writes: calendar_event shows this
    -- plus the writes. An empty array: the server does not have it.
    CREATE TABLE calendar_server_state (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        calendar_id INTEGER NOT NULL REFERENCES calendar(id) ON DELETE CASCADE,
        root_remote_id TEXT NOT NULL,
        events_json TEXT NOT NULL,
        UNIQUE (calendar_id, root_remote_id)
    );
    """

    private static let v7 = """
    -- Properties the app does not show but a copy of the event has to keep, as the backend wrote them. NULL: not read
    -- yet. Dropping the cursors makes the next synchronization read every calendar again and fill them in.
    ALTER TABLE calendar_event ADD COLUMN provider_data TEXT;
    UPDATE calendar SET cursor = NULL;

    -- The write was refused together with others in one request and is now sent by itself.
    ALTER TABLE calendar_write ADD COLUMN is_separate INTEGER NOT NULL DEFAULT 0;
    -- How many earlier writes of the same edit are not confirmed. More than there are rows: the calendar they were for
    -- was removed, and this one must not be sent (it may delete the event that was to be created there).
    ALTER TABLE calendar_write ADD COLUMN waits_for INTEGER NOT NULL DEFAULT 0;
    """

    // Invitations in messages, see StoreInvitations.
    private static let v8 = """
    -- The UID and the SEQUENCE of iCalendar: a message is matched to an event by them. NULL: not read yet; as in v7, the
    -- next synchronization reads every calendar again.
    ALTER TABLE calendar_event ADD COLUMN ical_uid TEXT;
    ALTER TABLE calendar_event ADD COLUMN sequence INTEGER;
    CREATE INDEX calendar_event_uid ON calendar_event(ical_uid);
    CREATE INDEX calendar_event_unanswered ON calendar_event(calendar_id) WHERE my_response = 'needsAction';
    UPDATE calendar SET cursor = NULL;

    -- Whether the message has an iCalendar part. NULL: not known, because the body is not loaded or was loaded before
    -- this column existed; the engine looks through the latter ones.
    ALTER TABLE message ADD COLUMN has_invitation INTEGER;
    CREATE INDEX message_unexamined ON message(account_id, date) WHERE body_state = 'loaded' AND has_invitation IS NULL;
    CREATE TABLE invitation (
        message_id INTEGER PRIMARY KEY REFERENCES message(id) ON DELETE CASCADE,
        ics TEXT NOT NULL
    );
    """

    private static let v9 = """
    -- Minutes before the start, for events that leave it to the calendar.
    ALTER TABLE calendar ADD COLUMN default_reminders_json TEXT NOT NULL DEFAULT '[]';
    -- EventReminders. NULL: not known. As in v7, the next synchronization reads every calendar again and fills them in.
    ALTER TABLE calendar_event ADD COLUMN reminders_json TEXT;
    UPDATE calendar SET cursor = NULL;
    """

    // The owner's addresses and signatures (StoreSenders) and the address book (StoreContacts).
    private static let v11 = """
    CREATE TABLE signature (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        name TEXT NOT NULL,
        html TEXT NOT NULL,
        -- The address (lowercase) whose signature on the server this one came from. NULL: made here.
        server_key TEXT,
        -- What the server has now. Differs from html: the user has edited it, and the server no longer changes it.
        server_html TEXT,
        -- Deleted here: stays, so that the next synchronization does not bring it back.
        is_deleted INTEGER NOT NULL DEFAULT 0,
        UNIQUE (account_id, server_key)
    );

    CREATE TABLE identity (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        email TEXT NOT NULL,
        -- The address in lowercase.
        email_key TEXT NOT NULL,
        name TEXT,
        reply_to TEXT,
        -- account: the address of the account itself, always there. server: set up on the server. local: added here.
        origin TEXT NOT NULL,
        is_default INTEGER NOT NULL DEFAULT 0,
        -- automatic: the signature of the default address. none, chosen (signature_id).
        signature_mode TEXT NOT NULL DEFAULT 'automatic',
        signature_id INTEGER REFERENCES signature(id) ON DELETE SET NULL,
        UNIQUE (account_id, email_key)
    );
    CREATE INDEX identity_signature ON identity(signature_id);
    INSERT INTO identity (account_id, email, email_key, origin, is_default)
        SELECT id, email, lower(trim(email)), 'account', 1 FROM account;

    CREATE TABLE contact (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        -- saved, other: the lists of the server's address book. local: made here.
        list TEXT NOT NULL,
        remote_id TEXT,
        name TEXT,
        emails_json TEXT NOT NULL DEFAULT '[]',
        -- The user's edits of a contact from the server; they win and never leave this Mac. NULL: not edited.
        own_name TEXT,
        own_emails_json TEXT,
        note TEXT NOT NULL DEFAULT '',
        UNIQUE (account_id, list, remote_id)
    );

    CREATE TABLE contact_list (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        list TEXT NOT NULL,
        cursor BLOB,
        UNIQUE (account_id, list)
    );
    """

    // Mailing lists, see StoreUnsubscribe.
    private static let v12 = """
    -- Whether the message says how to unsubscribe. NULL: not known, because the body is not loaded or was loaded before
    -- this column existed; the engine looks through the latter ones.
    ALTER TABLE message ADD COLUMN has_unsubscribe INTEGER;
    CREATE INDEX message_unsubscribe_unexamined ON message(account_id, date) WHERE body_state = 'loaded' AND has_unsubscribe IS NULL;
    CREATE TABLE unsubscribe_offer (
        message_id INTEGER PRIMARY KEY REFERENCES message(id) ON DELETE CASCADE,
        -- List-Id, or the sender's address if there is none.
        list_key TEXT NOT NULL,
        offer_json TEXT NOT NULL
    );
    CREATE INDEX unsubscribe_offer_list ON unsubscribe_offer(list_key);
    -- Lists the user has left. Not tied to messages: those get deleted.
    CREATE TABLE unsubscribed_list (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        list_key TEXT NOT NULL,
        way TEXT NOT NULL,
        at INTEGER NOT NULL,
        UNIQUE (account_id, list_key)
    );
    """

    private static let v13 = """
    -- What has to happen at a certain time, see StoreSchedule.
    CREATE TABLE scheduled_item (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        -- snooze, reminder, send
        kind TEXT NOT NULL,
        -- waiting, late (a message that asks before it is sent), returned (at the top of the inbox)
        state TEXT NOT NULL,
        due_at INTEGER NOT NULL,
        created_at INTEGER NOT NULL,
        -- A message of the conversation. NULL: not in the database now; it is found again by the ids below.
        message_id INTEGER REFERENCES message(id) ON DELETE SET NULL,
        remote_id TEXT,
        rfc_message_id TEXT,
        draft_id INTEGER UNIQUE REFERENCES draft(id) ON DELETE CASCADE,
        returned_at INTEGER,
        reason TEXT,
        is_seen INTEGER NOT NULL DEFAULT 0,
        problem TEXT
    );
    CREATE INDEX scheduled_item_due ON scheduled_item(account_id, state, due_at);
    CREATE INDEX scheduled_item_message ON scheduled_item(message_id);
    """

    // What happens to arriving mail: blocked senders, muted conversations, the Screener. See StorePolicy.
    private static let v14 = """
    -- The first address in From, in lowercase. Virtual: only the index takes space.
    ALTER TABLE message ADD COLUMN sender_key TEXT GENERATED ALWAYS AS (lower(trim(json_extract(from_json, '$[0].email')))) VIRTUAL;
    CREATE INDEX message_sender ON message(account_id, sender_key, date);

    CREATE TABLE mail_policy (
        account_id INTEGER PRIMARY KEY REFERENCES account(id) ON DELETE CASCADE,
        -- Where mail from blocked senders goes: trash, junk.
        blocked_place TEXT NOT NULL DEFAULT 'trash',
        -- Senders are also blocked on the server, if it can do that.
        blocks_on_server INTEGER NOT NULL DEFAULT 1,
        -- When the Screener was turned on. NULL: it is off.
        screening_since INTEGER
    );

    CREATE TABLE sender_rule (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        -- SenderKey: an address in lowercase, or a domain as "@example.com".
        key TEXT NOT NULL,
        -- allowed, blocked. NULL: nothing is decided.
        decision TEXT,
        decided_at INTEGER,
        -- always, never. NULL: as in the settings.
        notify TEXT,
        UNIQUE (account_id, key)
    );

    -- Filters this app has made on the server.
    CREATE TABLE sender_filter (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        key TEXT NOT NULL,
        place TEXT NOT NULL,
        remote_id TEXT NOT NULL,
        UNIQUE (account_id, key)
    );

    -- Not tied to rows of `thread`: those are merged, and deleted together with their last message.
    CREATE TABLE muted_conversation (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        -- "thread:" and the server's id of the thread, "rfc:" and a Message-ID the conversation mentions, or "local:" and
        -- thread.id. A conversation usually has several keys, any of them is enough.
        key TEXT NOT NULL,
        muted_at INTEGER NOT NULL,
        UNIQUE (account_id, key)
    );

    -- Senders whose mail was here before the Screener was turned on.
    CREATE TABLE known_sender (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        email TEXT NOT NULL,
        UNIQUE (account_id, email)
    );

    -- Messages the policy has taken out of Inbox. If one comes back, somebody wants it there.
    CREATE TABLE policy_log (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        message_key TEXT NOT NULL,
        at INTEGER NOT NULL,
        UNIQUE (account_id, message_key)
    );
    """

    // Mailing lists by the headers (StoreLists) and people (StorePerson).
    private static let v15 = """
    -- Whether the header has been looked through for signs of a mailing list. 0: the message came before this column existed,
    -- or the backend cannot tell; the engine goes through such messages in the background.
    ALTER TABLE message ADD COLUMN list_examined INTEGER NOT NULL DEFAULT 0;
    CREATE INDEX message_list_unexamined ON message(account_id, date) WHERE list_examined = 0;
    -- Messages sent to many people at once.
    CREATE TABLE list_message (
        message_id INTEGER PRIMARY KEY REFERENCES message(id) ON DELETE CASCADE,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        -- As in unsubscribe_offer.
        list_key TEXT NOT NULL,
        -- There is a link to unsubscribe with.
        offers INTEGER NOT NULL
    );
    CREATE INDEX list_message_list ON list_message(account_id, list_key);
    INSERT INTO list_message (message_id, account_id, list_key, offers)
        SELECT u.message_id, m.account_id, u.list_key, 1 FROM unsubscribe_offer u JOIN message m ON m.id = u.message_id;
    -- The last attempt to leave a list, if it failed.
    CREATE TABLE unsubscribe_failure (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        list_key TEXT NOT NULL,
        message TEXT NOT NULL,
        at INTEGER NOT NULL,
        UNIQUE (account_id, list_key)
    );

    -- Every address in From, To and Cc, lowercase.
    CREATE TABLE message_person (
        id INTEGER PRIMARY KEY,
        message_id INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
        email TEXT NOT NULL
    );
    CREATE INDEX message_person_email ON message_person(email, message_id);
    CREATE INDEX message_person_message ON message_person(message_id);
    INSERT INTO message_person (message_id, email)
        SELECT id, email FROM (
            SELECT m.id, lower(trim(json_extract(a.value, '$.email'))) AS email FROM message m, json_each(m.from_json) a
            UNION SELECT m.id, lower(trim(json_extract(a.value, '$.email'))) FROM message m, json_each(m.to_json) a
            UNION SELECT m.id, lower(trim(json_extract(a.value, '$.email'))) FROM message m, json_each(m.cc_json) a)
        WHERE email <> '';
    CREATE TRIGGER message_person_insert AFTER INSERT ON message BEGIN
        INSERT INTO message_person (message_id, email)
            SELECT DISTINCT new.id, lower(trim(json_extract(value, '$.email'))) FROM (
                SELECT value FROM json_each(new.from_json) UNION ALL SELECT value FROM json_each(new.to_json)
                UNION ALL SELECT value FROM json_each(new.cc_json))
            WHERE trim(json_extract(value, '$.email')) <> '';
    END;
    CREATE TRIGGER message_person_update AFTER UPDATE OF from_json, to_json, cc_json ON message
    WHEN new.from_json <> old.from_json OR new.to_json <> old.to_json OR new.cc_json <> old.cc_json BEGIN
        DELETE FROM message_person WHERE message_id = new.id;
        INSERT INTO message_person (message_id, email)
            SELECT DISTINCT new.id, lower(trim(json_extract(value, '$.email'))) FROM (
                SELECT value FROM json_each(new.from_json) UNION ALL SELECT value FROM json_each(new.to_json)
                UNION ALL SELECT value FROM json_each(new.cc_json))
            WHERE trim(json_extract(value, '$.email')) <> '';
    END;

    -- Notes about people who are not contacts. Of the user, not of an account: they go with the last one.
    CREATE TABLE person_note (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        email TEXT NOT NULL UNIQUE,
        note TEXT NOT NULL,
        updated_at INTEGER NOT NULL
    );
    CREATE TRIGGER person_note_last_account AFTER DELETE ON account WHEN NOT EXISTS (SELECT 1 FROM account) BEGIN
        DELETE FROM person_note;
    END;
    """

    private static let v16 = """
    -- Tabs over the list of Inbox, each with the mail one search finds.
    CREATE TABLE inbox_split (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        -- From left to right. A conversation belongs to the first split that matches it.
        position INTEGER NOT NULL,
        name TEXT NOT NULL,
        -- As typed: what "7d" or "in:work" means is worked out anew every time.
        query TEXT NOT NULL,
        icon TEXT,
        color INTEGER,
        keeps_in_main INTEGER NOT NULL DEFAULT 0,
        notifies INTEGER NOT NULL DEFAULT 1
    );
    CREATE INDEX inbox_split_account ON inbox_split(account_id, position);
    """

    private static let v17 = """
    -- Which part of Inbox a conversation belongs to, when the user has said so: 'people', 'notifications' or 'newsletters'.
    -- The key is the same as in inbox_mark.
    CREATE TABLE inbox_category (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        message_key TEXT NOT NULL,
        category TEXT NOT NULL,
        UNIQUE (account_id, message_key)
    );
    -- The same for all mail of a sender. The address is in lowercase.
    CREATE TABLE inbox_sender_category (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account_id INTEGER NOT NULL REFERENCES account(id) ON DELETE CASCADE,
        email TEXT NOT NULL,
        category TEXT NOT NULL,
        UNIQUE (account_id, email)
    );
    """

    private static let v18 = """
    -- The owner's name as the user has typed it here; it wins over account.display_name, which is the server's. NULL: not typed.
    ALTER TABLE account ADD COLUMN own_name TEXT;
    ALTER TABLE account ADD COLUMN photo_url TEXT;
    -- With a password no server tells a name: the one on the account's address was typed here.
    UPDATE account SET own_name = (SELECT name FROM identity WHERE account_id = account.id AND origin = 'account') WHERE kind = 'imap';
    UPDATE identity SET name = NULL WHERE origin = 'account' AND account_id IN (SELECT id FROM account WHERE kind = 'imap');
    """

    private static let v19 = """
    -- The name of an address set up on the server, as the user has typed it here; it wins over identity.name, which is the
    -- server's there. NULL: not typed.
    ALTER TABLE identity ADD COLUMN own_name TEXT;
    """
}
