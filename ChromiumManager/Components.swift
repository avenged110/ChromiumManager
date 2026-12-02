// MARK: - Components.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only

import CryptoKit
import Foundation

/// One independently selectable part of a backup. Each component is declared entirely as data:
/// which pref paths it owns in each prefs file, which SQLite table it owns, and whether it
/// carries the Sessions folder. Backup and restore are generic over these declarations.
enum Component: String, CaseIterable, Identifiable {
    case flags
    case searchEngines = "search-engines"
    case bookmarks
    case settings
    case cookies
    case tabs
    case extensions

    var id: String { rawValue }
    var file: String { "\(rawValue).json" }

    var title: String {
        switch self {
        case .flags: return "Flags"
        case .searchEngines: return "Search engines"
        case .bookmarks: return "Bookmarks"
        case .settings: return "Settings"
        case .cookies: return "Cookies"
        case .tabs: return "Open tabs and windows"
        case .extensions: return "Extensions"
        }
    }

    var detail: String {
        switch self {
        case .flags: return "Everything customized in chrome://flags."
        case .searchEngines: return "Your search engines and shortcuts, plus the default."
        case .bookmarks: return "The bookmarks bar, other bookmarks, and mobile bookmarks."
        case .settings: return "Everything else in chrome://settings, including site permissions and the profile's name and avatar."
        case .cookies: return "All cookies (signed-in sessions). Treat the backup like a password."
        case .tabs: return "The last session's windows, tabs, and tab groups."
        case .extensions: return "Unpacked extensions and their settings, restored to ~/Documents/Chromium Manager/Extensions."
        }
    }

    /// Paths in `Local State` (browser-wide).
    var localStatePaths: [String] {
        switch self {
        case .flags: return ["browser.enabled_labs_experiments", "browser.enabled_labs_experiments_origin_lists"]
        case .settings:
            return ["browser.confirm_to_quit", "browser.hovercard", "hardware_acceleration_mode", "dns_over_https",
                    "background_mode", "performance_tuning.battery_saver_mode", "performance_tuning.high_efficiency_mode",
                    "performance_tuning.intervention_notification", "settings", "task_manager"]
        default: return []
        }
    }

    /// Untracked paths in the profile's `Preferences`.
    var preferencesPaths: [String] {
        switch self {
        case .searchEngines:
            return ["default_search_provider", "default_search_provider_data", "site_search_settings"]
        default: return []
        }
    }

    /// The settings component captures the whole `Preferences` file except these paths, so
    /// settings this list has never heard of (including ones added by future Chromium versions)
    /// are still backed up. Excluded: what other components own, what the user handles
    /// separately (extensions, passwords), and state that belongs to one machine or install
    /// (identity, sync, window positions, caches, counters and timestamps).
    static let settingsExcluded: Set<String> = Set(Component.allCases.filter { $0 != .settings }.flatMap(\.preferencesPaths)).union([
        // Owned by other components, or by Secure Preferences (which this component's
        // `securePaths` cover: startup, home page and Developer mode).
        "extensions", "protection", "pinned_tabs", "session", "homepage", "homepage_is_newtabpage",
        "browser.show_home_button", "sessions", "saved_tab_groups",
        // Tab group "don't ask again" choices are kept; only this hint counter is left out.
        "tab_groups.editor_bubble",
        // Identity, sync and accounts.
        "account_info", "account_tracker_service_last_update", "signin", "sync", "google", "gaia_cookie",
        "invalidation", "gcm", "enterprise_profile_guid", "dual_layer_user_pref_store",
        "should_read_incoming_syncing_theme_prefs", "syncing_theme_prefs_migrated_to_non_syncing",
        "total_passwords_available_for_account", "total_passwords_available_for_profile",
        // Profile identity and lifecycle.
        "profile.avatar_index", "profile.background_password_check", "profile.created_by_version",
        "profile.creation_time", "profile.exit_type", "profile.family_link_user_state",
        "profile.family_member_role", "profile.isolated_web_app", "profile.last_engagement_time",
        "profile.last_time_obsolete_http_credentials_removed", "profile.last_time_password_store_metrics_reported",
        "profile.managed", "profile.managed_user_id", "profile.name", "profile.password_hash_data_list",
        "profile.safety_hub_menu_notifications", "profile.were_old_google_logins_removed",
        "profile.using_default_name", "profile.using_default_avatar", "profile.using_gaia_avatar",
        // Window positions and machine-specific locations.
        "browser.window_placement", "browser.window_placement_popup", "browser.app_window_placement",
        "browser.last_clear_browsing_data_tab", "selectfile", "media", "media_router", "countryid_at_install",
        // Caches, counters, timestamps and one-time migrations.
        "ack_existing_ntp_extensions", "announcement_notification_service_first_run_time", "apps",
        "autocomplete", "bookmark_editor", "colorpicker", "commerce_daily_metrics_last_update_time",
        "default_apps_install_state", "domain_diversity", "https_upgrade_navigations", "in_product_help",
        "login_detection", "migrated_user_scripts_toggle", "optimization_guide", "persistent_notifications",
        "segmentation_platform", "tab_group_saves_ui_update_migrated", "web_apps", "webauthn",
        "zerosuggest", "updateclientdata", "updateclientlastupdatecheckerror", "data_sharing", "dips",
        "privacy_budget", "user_experience_metrics",
    ])

    /// The settings component's `Preferences` paths in `doc`: every top-level key, descending
    /// into a key only where part of it is excluded.
    static func settingsPaths(in doc: JSON, excluded: Set<String> = settingsExcluded) -> [String] {
        var paths: [String] = []
        func walk(_ pairs: [(String, JSON)], _ prefix: String) {
            for (key, value) in pairs where !key.contains(".") {
                let path = prefix + key
                guard !excluded.contains(path) else { continue }
                if case .object(let children) = value, excluded.contains(where: { $0.hasPrefix(path + ".") }) {
                    walk(children, path + ".")
                } else {
                    paths.append(path)
                }
            }
        }
        if case .object(let pairs) = doc { walk(pairs, "") }
        return paths
    }

    /// The profile's name and avatar, from its entry in `Local State`'s profile list
    /// (`profile.info_cache.<profile>`). Chromium shows these, not the stale copies in `Preferences`.
    /// Restored into the target profile's entry, whatever that profile's folder is called.
    static let profileInfoKeys = [
        "name", "is_using_default_name", "avatar_icon", "is_using_default_avatar",
        "is_using_new_placeholder_avatar_icon", "default_avatar_fill_color", "default_avatar_stroke_color",
        "profile_color_seed", "profile_highlight_color",
    ]

    static func profileInfoPath(_ profile: String) -> String { "profile.info_cache.\(profile)" }

    /// Tracked (MAC-protected) paths in the profile's `Secure Preferences`.
    var securePaths: [String] {
        switch self {
        case .searchEngines: return ["default_search_provider_data.template_url_data"]
        case .settings:
            // On-startup behavior, startup pages, home button and home page, and the
            // Developer mode switch in chrome://extensions.
            return ["session.restore_on_startup", "session.startup_urls", "homepage",
                    "homepage_is_newtabpage", "browser.show_home_button", "extensions.ui.developer_mode"]
        default: return []
        }
    }

    var table: TableSpec? {
        switch self {
        case .searchEngines:
            return TableSpec(database: "Web Data", table: "keywords", encryptedColumn: "url_hash",
                             metaKeys: ["Builtin Keyword Version", "Builtin Keyword Country", "Starter Pack Keyword Version"],
                             requireSameMetaVersion: false, createDatabaseIfMissing: false)
        case .cookies:
            return TableSpec(database: "Cookies", table: "cookies", encryptedColumn: "encrypted_value",
                             metaKeys: [], requireSameMetaVersion: true, createDatabaseIfMissing: true)
        default: return nil
        }
    }

    /// The file or folder in the profile this component carries byte for byte, stored in the
    /// package at `profileItemPath` (the Sessions folder, the Bookmarks file).
    var profileItem: String? {
        switch self {
        case .tabs: return "Sessions"
        case .bookmarks: return "Bookmarks"
        default: return nil
        }
    }

    var profileItemPath: String? { profileItem.map { "\(rawValue)/\($0)" } }

    /// A profile may lack this item (one that has never had a bookmark has no Bookmarks file).
    /// The backup then records its absence in `file`, and restoring it removes the item.
    var profileItemMayBeAbsent: Bool { self == .bookmarks }

    /// Whether restoring writes OSCrypt data or signed prefs (and so needs the Keychain key).
    /// Restoring tabs signs the startup pref so the restored session opens.
    var needsSafeStorage: Bool { table != nil || !securePaths.isEmpty || self == .tabs }
}

struct TableSpec {
    let database: String
    let table: String
    /// OSCrypt-encrypted column, re-encrypted when the target Keychain key differs.
    let encryptedColumn: String
    /// `meta` rows restored along with the table.
    let metaKeys: [String]
    /// Refuse when the schema version in `meta` differs (cookie values embed version-specific data).
    let requireSameMetaVersion: Bool
    /// A fresh profile may not have created this database yet.
    let createDatabaseIfMissing: Bool
}

/// The values of a list of pref paths: paths that were set, and paths that were absent
/// (absent paths are removed on restore, returning them to Chromium's default).
struct PrefSet {
    var values: [(String, JSON)] = []
    var absent: [String] = []
    /// The set covers a whole space of paths (see `Component.settingsPaths`): on restore, paths
    /// in that space the backup did not have are removed too, so the result matches the backup.
    var complete = false
    /// For a complete set, the exclusion list in force when it was captured. A path that list
    /// excluded was never looked at, so the backup's lack of it says nothing: restore leaves it alone.
    var excluded: Set<String> = []

    init(capturing paths: [String], from doc: JSON, complete: Bool = false) {
        self.complete = complete
        if complete { excluded = Component.settingsExcluded }
        for path in paths {
            if let v = doc.value(at: path) { values.append((path, v)) } else { absent.append(path) }
        }
    }

    init(json: JSON) throws {
        guard case .object(let pairs)? = json["values"], let absent = json["absent"]?.arrayValue else {
            throw ManagerError("Malformed pref set")
        }
        values = pairs
        complete = json["complete"] == .bool(true)
        if complete {
            // Backups made before the list was recorded used today's list plus "safety_hub".
            excluded = Set(json["excluded"]?.arrayValue?.compactMap(\.stringValue)
                           ?? Array(Component.settingsExcluded) + ["safety_hub"])
        }
        self.absent = try absent.map {
            guard let s = $0.stringValue else { throw ManagerError("Malformed pref set") }
            return s
        }
    }

    var json: JSON {
        .object([("values", .object(values)), ("absent", .array(absent.map { .string($0) }))]
                 + (complete ? [("complete", .bool(true)), ("excluded", .array(excluded.sorted().map { .string($0) }))] : []))
    }

    /// For a complete set, adds to `absent` every settings path present in `doc` that the backup
    /// lacks. Applied to the target before writing, and to the result when verifying.
    func expanded(against doc: JSON) -> PrefSet {
        guard complete else { return self }
        var set = self
        let known = Set(paths)
        set.absent += Component.settingsPaths(in: doc, excluded: excluded.union(Component.settingsExcluded))
            .filter { !known.contains($0) }
        return set
    }
    var paths: [String] { values.map(\.0) + absent }

    func apply(to doc: inout JSON) throws {
        for (path, value) in values { try doc.set(path, value) }
        for path in absent { try doc.set(path, nil) }
    }

    func apply(to doc: inout JSON, signer: PrefSigner) throws {
        for (path, value) in values { try signer.set(path, value, in: &doc) }
        for path in absent { try signer.set(path, nil, in: &doc) }
    }

    /// Paths whose current value in `doc` differs from this set.
    func mismatches(in doc: JSON) -> [String] {
        values.filter { doc.value(at: $0.0) != $0.1 }.map(\.0) + absent.filter { doc.value(at: $0) != nil }
    }
}

/// A full copy of one SQLite table, with enough schema to recreate its database.
struct TableDump {
    var database: String
    var table: String
    var schema: [String]
    var meta: [(String, SQLValue)]
    var columns: [String]
    var rows: [[SQLValue]]

    /// A copy of the table. A damaged database is reported to `salvage`; salvaging, every row
    /// that can still be read is kept, and nil means nothing could be read, so the table is left out.
    static func capture(_ spec: TableSpec, profileDir: URL, salvage: Salvage = .strict) throws -> TableDump? {
        let url = profileDir.appendingPathComponent(spec.database)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ManagerError("\(spec.database) does not exist in this profile")
        }
        let db = try Database(url, readOnly: true)
        do {
            try db.integrityCheck()
        } catch {
            try salvage.damaged("This profile's \(spec.database) database is damaged (\(error.localizedDescription))")
            return try salvaged(spec, db: db, salvage: salvage)
        }
        let schema = try db.query(
            "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL AND (tbl_name=? OR tbl_name='meta') ORDER BY type DESC, name",
            [.text(spec.table)]
        ).compactMap { if case .text(let s) = $0[0] { return s }; return nil }
        var meta: [(String, SQLValue)] = []
        if try db.tableExists("meta") {
            for row in try db.query("SELECT key, value FROM meta ORDER BY key") {
                if case .text(let k) = row[0] { meta.append((k, row[1])) }
            }
        }
        let columns = try db.columns(spec.table).map(\.name)
        let list = columns.map { "\"\($0)\"" }.joined(separator: ",")
        let rows = try db.query("SELECT \(list) FROM \"\(spec.table)\" ORDER BY rowid")
        return TableDump(database: spec.database, table: spec.table, schema: schema, meta: meta, columns: columns, rows: rows)
    }

    /// What can still be read of a damaged database's table. Schema and meta are kept only when
    /// they read cleanly; the rows are whatever SQLite can still return.
    private static func salvaged(_ spec: TableSpec, db: Database, salvage: Salvage) throws -> TableDump? {
        guard let columns = try? db.columns(spec.table).map(\.name), !columns.isEmpty else {
            salvage.note("\(spec.table): its table can't be read at all, so it was left out")
            return nil
        }
        let schema = (try? db.query(
            "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL AND (tbl_name=? OR tbl_name='meta') ORDER BY type DESC, name",
            [.text(spec.table)]
        ).compactMap { row -> String? in if case .text(let s) = row[0] { return s }; return nil }) ?? []
        var meta: [(String, SQLValue)] = []
        if let rows = try? db.query("SELECT key, value FROM meta ORDER BY key") {
            for row in rows { if case .text(let k) = row[0] { meta.append((k, row[1])) } }
        }
        let (rows, unreadable, reachedEnd) = try db.salvageRows(spec.table, columns: columns)
        guard !rows.isEmpty else {
            salvage.note("\(spec.table): no row could be read, so it was left out")
            return nil
        }
        salvage.note("\(spec.table): kept the \(rows.count) rows that could be read"
            + (unreadable > 0 ? "; \(unreadable) could not be read" : "")
            + (reachedEnd ? "" : "; rows past the damage could not be reached"))
        return TableDump(database: spec.database, table: spec.table, schema: schema, meta: meta, columns: columns, rows: rows)
    }

    var json: JSON {
        .object([
            ("database", .string(database)),
            ("table", .string(table)),
            ("schema", .array(schema.map { .string($0) })),
            ("meta", .object(meta.map { ($0.0, $0.1.json) })),
            ("columns", .array(columns.map { .string($0) })),
            ("rows", .array(rows.map { .array($0.map(\.json)) })),
        ])
    }

    init(database: String, table: String, schema: [String], meta: [(String, SQLValue)], columns: [String], rows: [[SQLValue]]) {
        (self.database, self.table, self.schema, self.meta, self.columns, self.rows) = (database, table, schema, meta, columns, rows)
    }

    /// Decodes a dump. Malformed rows are reported to `salvage`; salvaging, they are left out.
    init(json: JSON, salvage: Salvage = .strict) throws {
        func strings(_ key: String) throws -> [String] {
            guard let a = json[key]?.arrayValue else { throw ManagerError("Malformed table dump: \(key)") }
            return try a.map { guard let s = $0.stringValue else { throw ManagerError("Malformed table dump") }; return s }
        }
        guard let database = json["database"]?.stringValue, let table = json["table"]?.stringValue,
              case .object(let meta)? = json["meta"], let rows = json["rows"]?.arrayValue else {
            throw ManagerError("Malformed table dump")
        }
        self.database = database
        self.table = table
        schema = try strings("schema")
        let columns = try strings("columns")
        self.columns = columns
        self.meta = try meta.map { ($0.0, try SQLValue(json: $0.1)) }
        var kept: [[SQLValue]] = []
        kept.reserveCapacity(rows.count)
        for row in rows {
            guard let cells = row.arrayValue, cells.count == columns.count,
                  let values = try? cells.map(SQLValue.init(json:)) else { continue }
            kept.append(values)
        }
        self.rows = kept
        if kept.count < rows.count {
            try salvage.damaged("\(rows.count - kept.count) of the backup's \(rows.count) \(table) rows are malformed")
        }
    }

    func metaValue(_ key: String) -> SQLValue? { meta.first(where: { $0.0 == key })?.1 }

    /// Counts OSCrypt values in the encrypted column, and how many decrypt correctly with `crypt`.
    /// Cookies are checked definitively: since cookie database version 24 Chromium prefixes each
    /// plaintext with SHA-256 of the cookie's domain, which a wrong key cannot reproduce.
    func decryptStats(column: String, crypt: OSCrypt?) -> (encrypted: Int, readable: Int) {
        guard let c = columns.firstIndex(of: column) else { return (0, 0) }
        let host = table == "cookies" && (metaValue("version").flatMap { if case .text(let v) = $0 { return Int(v) }; return nil } ?? 0) >= 24
            ? columns.firstIndex(of: "host_key") : nil
        var encrypted = 0, readable = 0
        for row in rows {
            guard let b = row[c].bytes, OSCrypt.isEncrypted(b) else { continue }
            encrypted += 1
            guard let plain = crypt?.decrypt(b) else { continue }
            if let host {
                guard case .text(let h) = row[host], plain.count >= 32,
                      plain.prefix(32) == Data(SHA256.hash(data: Data(h.utf8))) else { continue }
            }
            readable += 1
        }
        return (encrypted, readable)
    }
}
