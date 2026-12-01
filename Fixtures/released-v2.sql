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
CREATE TABLE record_metadata (
                record_id TEXT PRIMARY KEY NOT NULL REFERENCES records(id) ON DELETE CASCADE,
                metadata_json TEXT NOT NULL,
                sha256 TEXT NOT NULL
            );
CREATE TABLE features (
                id TEXT PRIMARY KEY NOT NULL,
                record_id TEXT NOT NULL REFERENCES records(id) ON DELETE CASCADE,
                ordinal INTEGER NOT NULL CHECK(ordinal >= 0),
                label TEXT NOT NULL,
                search_names TEXT NOT NULL,
                feature_json TEXT NOT NULL,
                sha256 TEXT NOT NULL,
                UNIQUE(record_id, ordinal)
            );
PRAGMA user_version = 2;
INSERT INTO folders VALUES ('33333333-3333-4333-8333-333333333333',NULL,'Synthetic project','2026-01-01T00:00:00Z');
INSERT INTO folders VALUES ('44444444-4444-4444-8444-444444444444','33333333-3333-4333-8333-333333333333','Synthetic shelf','2026-01-02T00:00:00Z');
UPDATE records SET folder_id = '44444444-4444-4444-8444-444444444444', name = 'Edited synthetic record', topology = 'circular';
INSERT INTO records(id,folder_id,import_id,name,original_header,bases,length,sha256,topology,created_at,deleted_at) VALUES ('55555555-5555-4555-8555-555555555555','33333333-3333-4333-8333-333333333333','11111111-1111-4111-8111-111111111111','Synthetic Trash record','synthetic original header','ACGTN',5,'d254552eaf2579aa2ecb2a56439c41472f8e7de08ab3f15e898705eada76fc2d','linear','2026-01-03T00:00:00Z','2026-02-01T00:00:00Z');
INSERT INTO record_metadata VALUES ('22222222-2222-4222-8222-222222222222','{"accession":"SYNTHETIC001","definition":"Synthetic migration fixture.","locus":"Synthetic","version":"SYNTHETIC001.1"}','6a22d0fac23cecd1b74db841f3ca9555f96bfb576e27075fa9cd15aa6e18705a');
INSERT INTO features VALUES ('66666666-6666-4666-8666-666666666666','22222222-2222-4222-8222-222222222222',0,'first','first','{"id":"66666666-6666-4666-8666-666666666666","label":"first","location":{"span":{"end":3,"partialEnd":false,"partialStart":false,"start":0}},"ordinal":0,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"1..3","type":"misc_feature"}','2c8f4020d625097e5ff734808a6781f75a8722ab0277aac3ae209a8dd4ba1247');
INSERT INTO features VALUES ('77777777-7777-4777-8777-777777777777','22222222-2222-4222-8222-222222222222',1,'second','second','{"id":"77777777-7777-4777-8777-777777777777","label":"second","location":{"span":{"end":5,"partialEnd":false,"partialStart":false,"start":3}},"ordinal":1,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"4..5","type":"misc_feature"}','e458a78b33839d5e2ed95df4d7db8fe3b9193aee2d56d2119fdcce46cab630f4');
INSERT INTO features VALUES ('88888888-8888-4888-8888-888888888888','55555555-5555-4555-8555-555555555555',0,'trashed marker','trashed marker','{"id":"88888888-8888-4888-8888-888888888888","label":"trashed marker","location":{"span":{"end":5,"partialEnd":false,"partialStart":false,"start":0}},"ordinal":0,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"1..5","type":"misc_feature"}','aca9a2456169bd91403ac95a1401e2d6b0cc5234068e01bf9c17159f204675b0');
