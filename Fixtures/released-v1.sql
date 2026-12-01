CREATE TABLE folders (
                        id TEXT PRIMARY KEY NOT NULL,
                        parent_id TEXT REFERENCES folders(id) ON DELETE RESTRICT,
                        name TEXT NOT NULL CHECK(length(trim(name)) > 0),
                        created_at TEXT NOT NULL
                    );
CREATE INDEX folders_parent ON folders(parent_id);
CREATE TABLE imports (
                        id TEXT PRIMARY KEY NOT NULL,
                        filename TEXT NOT NULL,
                        original_bytes BLOB NOT NULL,
                        sha256 TEXT NOT NULL,
                        imported_at TEXT NOT NULL
                    );
CREATE TABLE records (
                        id TEXT PRIMARY KEY NOT NULL,
                        folder_id TEXT REFERENCES folders(id) ON DELETE RESTRICT,
                        import_id TEXT NOT NULL REFERENCES imports(id) ON DELETE RESTRICT,
                        name TEXT NOT NULL CHECK(length(trim(name)) > 0),
                        original_header TEXT NOT NULL,
                        bases TEXT NOT NULL CHECK(length(bases) > 0 AND bases NOT GLOB '*[^ACGTRYSWKMBDHVN]*'),
                        length INTEGER NOT NULL CHECK(length = length(bases)),
                        sha256 TEXT NOT NULL,
                        topology TEXT NOT NULL DEFAULT 'unknown' CHECK(topology IN ('unknown','linear','circular')),
                        created_at TEXT NOT NULL,
                        deleted_at TEXT
                    );
CREATE INDEX records_folder ON records(folder_id, deleted_at, name COLLATE NOCASE);
CREATE INDEX records_name ON records(deleted_at, name COLLATE NOCASE);
PRAGMA user_version = 1;
INSERT INTO imports VALUES ('11111111-1111-4111-8111-111111111111','released.fasta',x'3e72656c65617365642d7631206865616465720a414347544e0a','80f79117364b999ea479cdf9ee2c9b59caa4af07cf8bb00d4fb9cae421107245','2026-01-01T00:00:00Z');
INSERT INTO records(id,import_id,name,original_header,bases,length,sha256,created_at) VALUES ('22222222-2222-4222-8222-222222222222','11111111-1111-4111-8111-111111111111','released-v1','released-v1 header','ACGTN',5,'d254552eaf2579aa2ecb2a56439c41472f8e7de08ab3f15e898705eada76fc2d','2026-01-01T00:00:00Z');
