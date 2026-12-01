-- Share bundle format 1 DDL, before folder identities.
PRAGMA application_id = 1396984642;
PRAGMA user_version = 1;

CREATE TABLE bundle_info (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL);

CREATE TABLE imports (
    id TEXT PRIMARY KEY NOT NULL,
    filename TEXT NOT NULL,
    original_bytes BLOB NOT NULL,
    sha256 TEXT NOT NULL,
    imported_at TEXT NOT NULL
);

CREATE TABLE bundle_records (
    id TEXT PRIMARY KEY NOT NULL,
    import_id TEXT NOT NULL REFERENCES imports(id),
    created_at TEXT NOT NULL,
    folder_path_json TEXT NOT NULL,
    scratch INTEGER NOT NULL CHECK(scratch IN (0, 1)),
    head_version_id TEXT NOT NULL
);

CREATE TABLE record_versions (
    id TEXT PRIMARY KEY NOT NULL,
    record_id TEXT NOT NULL REFERENCES bundle_records(id),
    number INTEGER NOT NULL CHECK(number > 0),
    predecessor_id TEXT,
    origin_version_id TEXT,
    created_at TEXT NOT NULL,
    kind TEXT NOT NULL CHECK(kind IN (
        'migration','import','duplicate','bundle_import',
        'rename','annotation','undo','redo','restore','notes',
        'set_origin','reverse_complement','set_topology','dna_edit','paste','accept_changes')),
    name TEXT NOT NULL CHECK(length(trim(name)) > 0),
    original_header TEXT NOT NULL,
    bases TEXT NOT NULL CHECK(length(bases) > 0 AND bases NOT GLOB '*[^ACGTRYSWKMBDHVN]*'),
    length INTEGER NOT NULL CHECK(length = length(bases)),
    sha256 TEXT NOT NULL,
    topology TEXT NOT NULL CHECK(topology IN ('unknown','linear','circular')),
    metadata_json TEXT,
    metadata_sha256 TEXT,
    content_sha256 TEXT NOT NULL,
    notes TEXT CHECK(notes IS NULL OR length(notes) > 0),
    UNIQUE(record_id, id),
    UNIQUE(record_id, number),
    CHECK((number = 1 AND predecessor_id IS NULL AND kind IN ('migration','import','duplicate','bundle_import')) OR
          (number > 1 AND predecessor_id IS NOT NULL AND kind NOT IN ('migration','import','duplicate','bundle_import'))),
    CHECK((kind = 'restore' AND origin_version_id IS NOT NULL) OR
          (kind != 'restore' AND origin_version_id IS NULL)),
    CHECK((metadata_json IS NULL AND metadata_sha256 IS NULL) OR
          (metadata_json IS NOT NULL AND metadata_sha256 IS NOT NULL))
);

CREATE TABLE version_features (
    version_id TEXT NOT NULL REFERENCES record_versions(id),
    feature_id TEXT NOT NULL,
    ordinal INTEGER NOT NULL CHECK(ordinal >= 0),
    label TEXT NOT NULL,
    search_names TEXT NOT NULL,
    feature_json TEXT NOT NULL,
    sha256 TEXT NOT NULL,
    PRIMARY KEY(version_id, feature_id),
    UNIQUE(version_id, ordinal)
);

CREATE TABLE version_operations (
    version_id TEXT PRIMARY KEY NOT NULL REFERENCES record_versions(id),
    operation_json TEXT NOT NULL,
    sha256 TEXT NOT NULL
);

CREATE TABLE record_links (
    id TEXT PRIMARY KEY NOT NULL,
    record_id TEXT NOT NULL REFERENCES bundle_records(id),
    version_id TEXT NOT NULL,
    kind TEXT NOT NULL CHECK(kind IN ('duplicate','bundle_import','backup_restore')),
    source_library_id TEXT,
    source_record_id TEXT NOT NULL,
    source_version_id TEXT NOT NULL,
    source_content_sha256 TEXT NOT NULL,
    source_file_sha256 TEXT,
    created_at TEXT NOT NULL,
    FOREIGN KEY(record_id, version_id) REFERENCES record_versions(record_id, id)
);
