PRAGMA foreign_keys=OFF;
BEGIN TRANSACTION;
CREATE TABLE folders (
                        id TEXT PRIMARY KEY NOT NULL,
                        parent_id TEXT REFERENCES folders(id) ON DELETE RESTRICT,
                        name TEXT NOT NULL CHECK(length(trim(name)) > 0),
                        created_at TEXT NOT NULL
                    );
INSERT INTO folders VALUES('33333333-3333-4333-8333-333333333333',NULL,'Synthetic project','2026-01-01T00:00:00Z');
INSERT INTO folders VALUES('44444444-4444-4444-8444-444444444444','33333333-3333-4333-8333-333333333333','Synthetic shelf','2026-01-02T00:00:00Z');
CREATE TABLE imports (
                        id TEXT PRIMARY KEY NOT NULL,
                        filename TEXT NOT NULL,
                        original_bytes BLOB NOT NULL,
                        sha256 TEXT NOT NULL,
                        imported_at TEXT NOT NULL
                    );
INSERT INTO imports VALUES('11111111-1111-4111-8111-111111111111','released.fasta',x'3e72656c65617365642d7631206865616465720a414347544e0a','80f79117364b999ea479cdf9ee2c9b59caa4af07cf8bb00d4fb9cae421107245','2026-01-01T00:00:00Z');
INSERT INTO imports VALUES('99478152-B116-40B7-B986-BF02A1B0EB69','synthetic-v3.fasta',x'3e53796e74686574696320763320696d706f72740a4143475441434754545447414343410a','8c99e0a22a303ccc6451736292a58eeac453ea75efb11e6d7e9961e7e54e5b6f','2026-11-17T15:07:39Z');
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
INSERT INTO records VALUES('22222222-2222-4222-8222-222222222222','44444444-4444-4444-8444-444444444444','11111111-1111-4111-8111-111111111111','Edited synthetic record','released-v1 header','ACGTN',5,'d254552eaf2579aa2ecb2a56439c41472f8e7de08ab3f15e898705eada76fc2d','circular','2026-01-01T00:00:00Z',NULL);
INSERT INTO records VALUES('55555555-5555-4555-8555-555555555555','33333333-3333-4333-8333-333333333333','11111111-1111-4111-8111-111111111111','Synthetic Trash record','synthetic original header','ACGTN',5,'d254552eaf2579aa2ecb2a56439c41472f8e7de08ab3f15e898705eada76fc2d','linear','2026-01-03T00:00:00Z','2026-02-01T00:00:00Z');
INSERT INTO records VALUES('61385ABE-D331-44F3-B658-7229F3638750','33333333-3333-4333-8333-333333333333','99478152-B116-40B7-B986-BF02A1B0EB69','Synthetic v3 import','Synthetic v3 import','ACGTACGTTTGACCA',15,'0415416c46fad08fb7d5db48072b4a42865d0789b56501304ce762debca5ce97','unknown','2026-11-17T15:07:39Z',NULL);
CREATE TABLE record_metadata (
                record_id TEXT PRIMARY KEY NOT NULL REFERENCES records(id) ON DELETE CASCADE,
                metadata_json TEXT NOT NULL,
                sha256 TEXT NOT NULL
            );
INSERT INTO record_metadata VALUES('22222222-2222-4222-8222-222222222222','{"accession":"SYNTHETIC001","definition":"Synthetic migration fixture.","locus":"Synthetic","version":"SYNTHETIC001.1"}','6a22d0fac23cecd1b74db841f3ca9555f96bfb576e27075fa9cd15aa6e18705a');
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
INSERT INTO features VALUES('88888888-8888-4888-8888-888888888888','55555555-5555-4555-8555-555555555555',0,'trashed marker','trashed marker','{"id":"88888888-8888-4888-8888-888888888888","label":"trashed marker","location":{"span":{"end":5,"partialEnd":false,"partialStart":false,"start":0}},"ordinal":0,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"1..5","type":"misc_feature"}','aca9a2456169bd91403ac95a1401e2d6b0cc5234068e01bf9c17159f204675b0');
INSERT INTO features VALUES('66666666-6666-4666-8666-666666666666','22222222-2222-4222-8222-222222222222',0,'first','first','{"id":"66666666-6666-4666-8666-666666666666","label":"first","location":{"span":{"end":3,"partialEnd":false,"partialStart":false,"start":0}},"ordinal":0,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"1..3","type":"misc_feature"}','2c8f4020d625097e5ff734808a6781f75a8722ab0277aac3ae209a8dd4ba1247');
INSERT INTO features VALUES('77777777-7777-4777-8777-777777777777','22222222-2222-4222-8222-222222222222',1,'second','second','{"id":"77777777-7777-4777-8777-777777777777","label":"second","location":{"span":{"end":5,"partialEnd":false,"partialStart":false,"start":3}},"ordinal":1,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"4..5","type":"misc_feature"}','e458a78b33839d5e2ed95df4d7db8fe3b9193aee2d56d2119fdcce46cab630f4');
INSERT INTO features VALUES('B0800AE4-092B-476A-B89A-AFEDE6CAAD71','61385ABE-D331-44F3-B658-7229F3638750',0,'Synthetic v3 gene','Synthetic v3 gene' || char(10) || 'Synthetic v3 gene','{"id":"B0800AE4-092B-476A-B89A-AFEDE6CAAD71","label":"Synthetic v3 gene","location":{"complement":{"_0":{"span":{"end":10,"partialEnd":false,"partialStart":false,"start":2}}}},"ordinal":0,"provenance":"Created in SeqDeck","qualifiers":[{"key":"label","raw":"\/label=\"Synthetic v3 gene\"","value":"Synthetic v3 gene"}],"rawLocation":"complement(3..10)","type":"gene"}','a34a3d507b981a8fa9bc19981ce8aa720b87050982cd0b76ed531c8cf0433374');
CREATE TABLE record_versions (
    id TEXT PRIMARY KEY NOT NULL,
    record_id TEXT NOT NULL REFERENCES records(id) ON DELETE RESTRICT,
    number INTEGER NOT NULL CHECK(number > 0),
    predecessor_id TEXT,
    origin_version_id TEXT,
    created_at TEXT NOT NULL,
    kind TEXT NOT NULL CHECK(kind IN ('migration','import','rename','annotation','undo','redo','restore')),
    name TEXT NOT NULL CHECK(length(trim(name)) > 0),
    original_header TEXT NOT NULL,
    bases TEXT NOT NULL CHECK(length(bases) > 0 AND bases NOT GLOB '*[^ACGTRYSWKMBDHVN]*'),
    length INTEGER NOT NULL CHECK(length = length(bases)),
    sha256 TEXT NOT NULL,
    topology TEXT NOT NULL CHECK(topology IN ('unknown','linear','circular')),
    metadata_json TEXT,
    metadata_sha256 TEXT,
    content_sha256 TEXT NOT NULL,
    UNIQUE(record_id, id),
    UNIQUE(record_id, number),
    FOREIGN KEY(record_id, predecessor_id) REFERENCES record_versions(record_id, id) ON DELETE RESTRICT,
    FOREIGN KEY(record_id, origin_version_id) REFERENCES record_versions(record_id, id) ON DELETE RESTRICT,
    CHECK((number = 1 AND predecessor_id IS NULL AND kind IN ('migration','import')) OR
          (number > 1 AND predecessor_id IS NOT NULL AND kind NOT IN ('migration','import'))),
    CHECK((kind = 'restore' AND origin_version_id IS NOT NULL) OR
          (kind != 'restore' AND origin_version_id IS NULL)),
    CHECK((metadata_json IS NULL AND metadata_sha256 IS NULL) OR
          (metadata_json IS NOT NULL AND metadata_sha256 IS NOT NULL))
);
INSERT INTO record_versions VALUES('9A0BF990-961B-4969-85E3-C56D12F4AF8E','22222222-2222-4222-8222-222222222222',1,NULL,NULL,'2026-11-17T15:07:39Z','migration','Edited synthetic record','released-v1 header','ACGTN',5,'d254552eaf2579aa2ecb2a56439c41472f8e7de08ab3f15e898705eada76fc2d','circular','{"accession":"SYNTHETIC001","definition":"Synthetic migration fixture.","locus":"Synthetic","version":"SYNTHETIC001.1"}','6a22d0fac23cecd1b74db841f3ca9555f96bfb576e27075fa9cd15aa6e18705a','8bc71333676cefdab102fd9bc47b3cdb082cab76d9c3063542fb2623ea833a95');
INSERT INTO record_versions VALUES('BD07CE89-7C79-4D35-A2FB-21FBE2C8BF04','55555555-5555-4555-8555-555555555555',1,NULL,NULL,'2026-11-17T15:07:39Z','migration','Synthetic Trash record','synthetic original header','ACGTN',5,'d254552eaf2579aa2ecb2a56439c41472f8e7de08ab3f15e898705eada76fc2d','linear',NULL,NULL,'2b617daf140be46c179d8399fdc19373a73021926c9bde4435a582a20611aa5b');
INSERT INTO record_versions VALUES('C6ADCFD0-DA45-45C7-9288-C09FDD8DC399','22222222-2222-4222-8222-222222222222',2,'9A0BF990-961B-4969-85E3-C56D12F4AF8E',NULL,'2026-11-17T15:07:39Z','rename','Synthetic v3 renamed','released-v1 header','ACGTN',5,'d254552eaf2579aa2ecb2a56439c41472f8e7de08ab3f15e898705eada76fc2d','circular','{"accession":"SYNTHETIC001","definition":"Synthetic migration fixture.","locus":"Synthetic","version":"SYNTHETIC001.1"}','6a22d0fac23cecd1b74db841f3ca9555f96bfb576e27075fa9cd15aa6e18705a','b23dd5339dc984f98b637354fa3868cb93e6b42a32ce1b334b11615cac88be28');
INSERT INTO record_versions VALUES('072ACD24-F145-4E76-8739-9BB25FC537D9','22222222-2222-4222-8222-222222222222',3,'C6ADCFD0-DA45-45C7-9288-C09FDD8DC399',NULL,'2026-11-17T15:07:39Z','annotation','Synthetic v3 renamed','released-v1 header','ACGTN',5,'d254552eaf2579aa2ecb2a56439c41472f8e7de08ab3f15e898705eada76fc2d','circular','{"accession":"SYNTHETIC001","definition":"Synthetic migration fixture.","locus":"Synthetic","version":"SYNTHETIC001.1"}','6a22d0fac23cecd1b74db841f3ca9555f96bfb576e27075fa9cd15aa6e18705a','2d8685f5075e9cae6e18785d0fdfb206cab160ce710d7f0df1b322972de52ad6');
INSERT INTO record_versions VALUES('E3D239A3-92E8-42D5-81A9-67D708BB2048','22222222-2222-4222-8222-222222222222',4,'072ACD24-F145-4E76-8739-9BB25FC537D9',NULL,'2026-11-17T15:07:39Z','undo','Synthetic v3 renamed','released-v1 header','ACGTN',5,'d254552eaf2579aa2ecb2a56439c41472f8e7de08ab3f15e898705eada76fc2d','circular','{"accession":"SYNTHETIC001","definition":"Synthetic migration fixture.","locus":"Synthetic","version":"SYNTHETIC001.1"}','6a22d0fac23cecd1b74db841f3ca9555f96bfb576e27075fa9cd15aa6e18705a','b23dd5339dc984f98b637354fa3868cb93e6b42a32ce1b334b11615cac88be28');
INSERT INTO record_versions VALUES('4D0F484E-58B1-42AF-A0E1-A471D9E31BA8','22222222-2222-4222-8222-222222222222',5,'E3D239A3-92E8-42D5-81A9-67D708BB2048',NULL,'2026-11-17T15:07:39Z','redo','Synthetic v3 renamed','released-v1 header','ACGTN',5,'d254552eaf2579aa2ecb2a56439c41472f8e7de08ab3f15e898705eada76fc2d','circular','{"accession":"SYNTHETIC001","definition":"Synthetic migration fixture.","locus":"Synthetic","version":"SYNTHETIC001.1"}','6a22d0fac23cecd1b74db841f3ca9555f96bfb576e27075fa9cd15aa6e18705a','2d8685f5075e9cae6e18785d0fdfb206cab160ce710d7f0df1b322972de52ad6');
INSERT INTO record_versions VALUES('31901347-5259-4D93-9484-CEB5097B5A88','22222222-2222-4222-8222-222222222222',6,'4D0F484E-58B1-42AF-A0E1-A471D9E31BA8','9A0BF990-961B-4969-85E3-C56D12F4AF8E','2026-11-17T15:07:39Z','restore','Edited synthetic record','released-v1 header','ACGTN',5,'d254552eaf2579aa2ecb2a56439c41472f8e7de08ab3f15e898705eada76fc2d','circular','{"accession":"SYNTHETIC001","definition":"Synthetic migration fixture.","locus":"Synthetic","version":"SYNTHETIC001.1"}','6a22d0fac23cecd1b74db841f3ca9555f96bfb576e27075fa9cd15aa6e18705a','8bc71333676cefdab102fd9bc47b3cdb082cab76d9c3063542fb2623ea833a95');
INSERT INTO record_versions VALUES('F06BECCA-360C-447E-8BB0-34ACF93B9E7B','61385ABE-D331-44F3-B658-7229F3638750',1,NULL,NULL,'2026-11-17T15:07:39Z','import','Synthetic v3 import','Synthetic v3 import','ACGTACGTTTGACCA',15,'0415416c46fad08fb7d5db48072b4a42865d0789b56501304ce762debca5ce97','unknown',NULL,NULL,'8265e228d766c9436704151a1fa886b4213bcd40d56ccc1a4dc8e5f529b01dce');
INSERT INTO record_versions VALUES('BC9416F5-424B-459C-9EB6-05E518831B6F','61385ABE-D331-44F3-B658-7229F3638750',2,'F06BECCA-360C-447E-8BB0-34ACF93B9E7B',NULL,'2026-11-17T15:07:39Z','annotation','Synthetic v3 import','Synthetic v3 import','ACGTACGTTTGACCA',15,'0415416c46fad08fb7d5db48072b4a42865d0789b56501304ce762debca5ce97','unknown',NULL,NULL,'61218ee2ede4297e67dc7989a5c7df28bcec8d8d9a3db7e2d629fd8c3691ea60');
CREATE TABLE version_features (
    version_id TEXT NOT NULL REFERENCES record_versions(id) ON DELETE RESTRICT DEFERRABLE INITIALLY DEFERRED,
    feature_id TEXT NOT NULL,
    ordinal INTEGER NOT NULL CHECK(ordinal >= 0),
    label TEXT NOT NULL,
    search_names TEXT NOT NULL,
    feature_json TEXT NOT NULL,
    sha256 TEXT NOT NULL,
    PRIMARY KEY(version_id, feature_id),
    UNIQUE(version_id, ordinal)
);
INSERT INTO version_features VALUES('9A0BF990-961B-4969-85E3-C56D12F4AF8E','66666666-6666-4666-8666-666666666666',0,'first','first','{"id":"66666666-6666-4666-8666-666666666666","label":"first","location":{"span":{"end":3,"partialEnd":false,"partialStart":false,"start":0}},"ordinal":0,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"1..3","type":"misc_feature"}','2c8f4020d625097e5ff734808a6781f75a8722ab0277aac3ae209a8dd4ba1247');
INSERT INTO version_features VALUES('9A0BF990-961B-4969-85E3-C56D12F4AF8E','77777777-7777-4777-8777-777777777777',1,'second','second','{"id":"77777777-7777-4777-8777-777777777777","label":"second","location":{"span":{"end":5,"partialEnd":false,"partialStart":false,"start":3}},"ordinal":1,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"4..5","type":"misc_feature"}','e458a78b33839d5e2ed95df4d7db8fe3b9193aee2d56d2119fdcce46cab630f4');
INSERT INTO version_features VALUES('BD07CE89-7C79-4D35-A2FB-21FBE2C8BF04','88888888-8888-4888-8888-888888888888',0,'trashed marker','trashed marker','{"id":"88888888-8888-4888-8888-888888888888","label":"trashed marker","location":{"span":{"end":5,"partialEnd":false,"partialStart":false,"start":0}},"ordinal":0,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"1..5","type":"misc_feature"}','aca9a2456169bd91403ac95a1401e2d6b0cc5234068e01bf9c17159f204675b0');
INSERT INTO version_features VALUES('C6ADCFD0-DA45-45C7-9288-C09FDD8DC399','66666666-6666-4666-8666-666666666666',0,'first','first','{"id":"66666666-6666-4666-8666-666666666666","label":"first","location":{"span":{"end":3,"partialEnd":false,"partialStart":false,"start":0}},"ordinal":0,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"1..3","type":"misc_feature"}','2c8f4020d625097e5ff734808a6781f75a8722ab0277aac3ae209a8dd4ba1247');
INSERT INTO version_features VALUES('C6ADCFD0-DA45-45C7-9288-C09FDD8DC399','77777777-7777-4777-8777-777777777777',1,'second','second','{"id":"77777777-7777-4777-8777-777777777777","label":"second","location":{"span":{"end":5,"partialEnd":false,"partialStart":false,"start":3}},"ordinal":1,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"4..5","type":"misc_feature"}','e458a78b33839d5e2ed95df4d7db8fe3b9193aee2d56d2119fdcce46cab630f4');
INSERT INTO version_features VALUES('072ACD24-F145-4E76-8739-9BB25FC537D9','66666666-6666-4666-8666-666666666666',0,'first','first','{"id":"66666666-6666-4666-8666-666666666666","label":"first","location":{"span":{"end":3,"partialEnd":false,"partialStart":false,"start":0}},"ordinal":0,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"1..3","type":"misc_feature"}','2c8f4020d625097e5ff734808a6781f75a8722ab0277aac3ae209a8dd4ba1247');
INSERT INTO version_features VALUES('072ACD24-F145-4E76-8739-9BB25FC537D9','77777777-7777-4777-8777-777777777777',1,'second','second','{"id":"77777777-7777-4777-8777-777777777777","label":"second","location":{"span":{"end":5,"partialEnd":false,"partialStart":false,"start":3}},"ordinal":1,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"4..5","type":"misc_feature"}','e458a78b33839d5e2ed95df4d7db8fe3b9193aee2d56d2119fdcce46cab630f4');
INSERT INTO version_features VALUES('072ACD24-F145-4E76-8739-9BB25FC537D9','BA07FF15-B7C5-4435-A5DB-4C987C613553',2,'Synthetic v3 marker','Synthetic v3 marker' || char(10) || 'Synthetic v3 marker','{"id":"BA07FF15-B7C5-4435-A5DB-4C987C613553","label":"Synthetic v3 marker","location":{"span":{"end":4,"partialEnd":false,"partialStart":false,"start":0}},"ordinal":2,"provenance":"Created in SeqDeck","qualifiers":[{"key":"label","raw":"\/label=\"Synthetic v3 marker\"","value":"Synthetic v3 marker"}],"rawLocation":"1..4","type":"misc_feature"}','5d19372578738be2f6e8ff442dad9db81b8eea0b7c9e6a25b08cf53f0a73031e');
INSERT INTO version_features VALUES('E3D239A3-92E8-42D5-81A9-67D708BB2048','66666666-6666-4666-8666-666666666666',0,'first','first','{"id":"66666666-6666-4666-8666-666666666666","label":"first","location":{"span":{"end":3,"partialEnd":false,"partialStart":false,"start":0}},"ordinal":0,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"1..3","type":"misc_feature"}','2c8f4020d625097e5ff734808a6781f75a8722ab0277aac3ae209a8dd4ba1247');
INSERT INTO version_features VALUES('E3D239A3-92E8-42D5-81A9-67D708BB2048','77777777-7777-4777-8777-777777777777',1,'second','second','{"id":"77777777-7777-4777-8777-777777777777","label":"second","location":{"span":{"end":5,"partialEnd":false,"partialStart":false,"start":3}},"ordinal":1,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"4..5","type":"misc_feature"}','e458a78b33839d5e2ed95df4d7db8fe3b9193aee2d56d2119fdcce46cab630f4');
INSERT INTO version_features VALUES('4D0F484E-58B1-42AF-A0E1-A471D9E31BA8','66666666-6666-4666-8666-666666666666',0,'first','first','{"id":"66666666-6666-4666-8666-666666666666","label":"first","location":{"span":{"end":3,"partialEnd":false,"partialStart":false,"start":0}},"ordinal":0,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"1..3","type":"misc_feature"}','2c8f4020d625097e5ff734808a6781f75a8722ab0277aac3ae209a8dd4ba1247');
INSERT INTO version_features VALUES('4D0F484E-58B1-42AF-A0E1-A471D9E31BA8','77777777-7777-4777-8777-777777777777',1,'second','second','{"id":"77777777-7777-4777-8777-777777777777","label":"second","location":{"span":{"end":5,"partialEnd":false,"partialStart":false,"start":3}},"ordinal":1,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"4..5","type":"misc_feature"}','e458a78b33839d5e2ed95df4d7db8fe3b9193aee2d56d2119fdcce46cab630f4');
INSERT INTO version_features VALUES('4D0F484E-58B1-42AF-A0E1-A471D9E31BA8','BA07FF15-B7C5-4435-A5DB-4C987C613553',2,'Synthetic v3 marker','Synthetic v3 marker' || char(10) || 'Synthetic v3 marker','{"id":"BA07FF15-B7C5-4435-A5DB-4C987C613553","label":"Synthetic v3 marker","location":{"span":{"end":4,"partialEnd":false,"partialStart":false,"start":0}},"ordinal":2,"provenance":"Created in SeqDeck","qualifiers":[{"key":"label","raw":"\/label=\"Synthetic v3 marker\"","value":"Synthetic v3 marker"}],"rawLocation":"1..4","type":"misc_feature"}','5d19372578738be2f6e8ff442dad9db81b8eea0b7c9e6a25b08cf53f0a73031e');
INSERT INTO version_features VALUES('31901347-5259-4D93-9484-CEB5097B5A88','66666666-6666-4666-8666-666666666666',0,'first','first','{"id":"66666666-6666-4666-8666-666666666666","label":"first","location":{"span":{"end":3,"partialEnd":false,"partialStart":false,"start":0}},"ordinal":0,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"1..3","type":"misc_feature"}','2c8f4020d625097e5ff734808a6781f75a8722ab0277aac3ae209a8dd4ba1247');
INSERT INTO version_features VALUES('31901347-5259-4D93-9484-CEB5097B5A88','77777777-7777-4777-8777-777777777777',1,'second','second','{"id":"77777777-7777-4777-8777-777777777777","label":"second","location":{"span":{"end":5,"partialEnd":false,"partialStart":false,"start":3}},"ordinal":1,"provenance":"Synthetic fixture","qualifiers":[],"rawLocation":"4..5","type":"misc_feature"}','e458a78b33839d5e2ed95df4d7db8fe3b9193aee2d56d2119fdcce46cab630f4');
INSERT INTO version_features VALUES('BC9416F5-424B-459C-9EB6-05E518831B6F','B0800AE4-092B-476A-B89A-AFEDE6CAAD71',0,'Synthetic v3 gene','Synthetic v3 gene' || char(10) || 'Synthetic v3 gene','{"id":"B0800AE4-092B-476A-B89A-AFEDE6CAAD71","label":"Synthetic v3 gene","location":{"complement":{"_0":{"span":{"end":10,"partialEnd":false,"partialStart":false,"start":2}}}},"ordinal":0,"provenance":"Created in SeqDeck","qualifiers":[{"key":"label","raw":"\/label=\"Synthetic v3 gene\"","value":"Synthetic v3 gene"}],"rawLocation":"complement(3..10)","type":"gene"}','a34a3d507b981a8fa9bc19981ce8aa720b87050982cd0b76ed531c8cf0433374');
CREATE TABLE record_heads (
    record_id TEXT PRIMARY KEY NOT NULL REFERENCES records(id) ON DELETE RESTRICT,
    current_version_id TEXT NOT NULL,
    FOREIGN KEY(record_id, current_version_id) REFERENCES record_versions(record_id, id) ON DELETE RESTRICT
);
INSERT INTO record_heads VALUES('22222222-2222-4222-8222-222222222222','31901347-5259-4D93-9484-CEB5097B5A88');
INSERT INTO record_heads VALUES('55555555-5555-4555-8555-555555555555','BD07CE89-7C79-4D35-A2FB-21FBE2C8BF04');
INSERT INTO record_heads VALUES('61385ABE-D331-44F3-B658-7229F3638750','BC9416F5-424B-459C-9EB6-05E518831B6F');
CREATE TRIGGER record_versions_no_update BEFORE UPDATE ON record_versions
BEGIN SELECT RAISE(ABORT, 'Historical versions are immutable'); END;
CREATE TRIGGER record_versions_no_delete BEFORE DELETE ON record_versions
BEGIN SELECT RAISE(ABORT, 'Historical versions are immutable'); END;
CREATE TRIGGER version_features_no_update BEFORE UPDATE ON version_features
BEGIN SELECT RAISE(ABORT, 'Historical versions are immutable'); END;
CREATE TRIGGER version_features_no_delete BEFORE DELETE ON version_features
BEGIN SELECT RAISE(ABORT, 'Historical versions are immutable'); END;
CREATE TRIGGER version_features_sealed BEFORE INSERT ON version_features
WHEN EXISTS(SELECT 1 FROM record_versions WHERE id = NEW.version_id)
BEGIN SELECT RAISE(ABORT, 'Historical versions are immutable'); END;
CREATE TRIGGER record_versions_append BEFORE INSERT ON record_versions
WHEN EXISTS(SELECT 1 FROM record_versions WHERE id = NEW.id)
  OR NEW.number != coalesce((SELECT max(number) + 1 FROM record_versions WHERE record_id = NEW.record_id), 1)
  OR (NEW.number > 1 AND NEW.predecessor_id IS NOT
      (SELECT id FROM record_versions WHERE record_id = NEW.record_id ORDER BY number DESC LIMIT 1))
  OR (NEW.origin_version_id IS NOT NULL AND NOT EXISTS
      (SELECT 1 FROM record_versions WHERE record_id = NEW.record_id AND id = NEW.origin_version_id AND number < NEW.number))
BEGIN SELECT RAISE(ABORT, 'Versions must append to their own history'); END;
CREATE TRIGGER record_heads_latest_insert BEFORE INSERT ON record_heads
WHEN NEW.current_version_id IS NOT
    (SELECT id FROM record_versions WHERE record_id = NEW.record_id ORDER BY number DESC LIMIT 1)
BEGIN SELECT RAISE(ABORT, 'Current version must be the latest owned version'); END;
CREATE TRIGGER record_heads_latest_update BEFORE UPDATE ON record_heads
WHEN NEW.current_version_id IS NOT
    (SELECT id FROM record_versions WHERE record_id = NEW.record_id ORDER BY number DESC LIMIT 1)
BEGIN SELECT RAISE(ABORT, 'Current version must be the latest owned version'); END;
CREATE TRIGGER record_heads_no_delete BEFORE DELETE ON record_heads
BEGIN SELECT RAISE(ABORT, 'Managed records must retain a current version'); END;
CREATE TRIGGER record_heads_identity BEFORE UPDATE OF record_id ON record_heads
WHEN OLD.record_id != NEW.record_id
BEGIN SELECT RAISE(ABORT, 'Record identity is immutable'); END;
CREATE INDEX folders_parent ON folders(parent_id);
CREATE INDEX records_folder ON records(folder_id, deleted_at, name COLLATE NOCASE);
CREATE INDEX records_name ON records(deleted_at, name COLLATE NOCASE);
PRAGMA user_version = 3;
COMMIT;
