use std::{env, fs, path::PathBuf};

fn main() {
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    let target = env::var("TARGET").unwrap();
    let windows = target.contains("windows");
    let mut config = String::from("#define STDC_HEADERS 1\n");
    for name in [
        "STDINT_H",
        "STDIO_H",
        "STDLIB_H",
        "STRING_H",
        "INTTYPES_H",
        "TIME_H",
        "ERRNO_H",
        "FCNTL_H",
        "SYS_STAT_H",
        "SYS_TYPES_H",
        "SOCKADDR_STORAGE",
        "LINGER",
    ] {
        config.push_str(&format!("#define HAVE_{name} 1\n"));
    }
    if !windows {
        for name in [
            "ARPA_INET_H",
            "NETDB_H",
            "NETINET_IN_H",
            "NETINET_TCP_H",
            "POLL_H",
            "STRINGS_H",
            "SYS_IOCTL_H",
            "SYS_POLL_H",
            "SYS_SOCKET_H",
            "SYS_UIO_H",
            "SYS_TIME_H",
            "UNISTD_H",
            "SYS_ERRNO_H",
        ] {
            config.push_str(&format!("#define HAVE_{name} 1\n"));
        }
        if target.contains("apple") {
            config.push_str("#define HAVE_SOCKADDR_LEN 1\n");
        }
    }
    fs::write(out.join("config.h"), config).unwrap();
    // Preserve the complete upstream source. Apply our bounded enumeration,
    // malformed-entry, crash, and security-enforcement checks only to the build
    // copy; see vendor/README.md.
    fn patch_once(source: &str, from: &str, to: &str, label: &str) -> String {
        assert!(
            source.contains(from),
            "expected libsmb2 patch anchor not found: {label}"
        );
        source.replacen(from, to, 1)
    }

    let original = fs::read_to_string("vendor/libsmb2/lib/libsmb2.c").unwrap();
    let mut patched = patch_once(
        &original,
        "uint32_t offset = 0;\n\n        do {",
        "uint32_t offset = 0;\n        if (vec->len > 8 * 1024 * 1024 || dir->index > 8 * 1024 * 1024 - vec->len) return -1;\n        dir->index += vec->len;\n\n        do {",
        "libsmb2.c dir bounds",
    );
    patched = patch_once(
        &patched,
        "ent = calloc(1, sizeof(struct smb2_dirent_internal));",
        "if (++dir->entries_seen > 50000) return -1;\n                ent = calloc(1, sizeof(struct smb2_dirent_internal));",
        "libsmb2.c entries cap",
    );
    patched = patch_once(
        &patched,
        "smb2_decode_fileidfulldirectoryinformation(smb2, &fs,\n                                                           &tmp_vec);",
        "if (smb2_decode_fileidfulldirectoryinformation(smb2, &fs, &tmp_vec) < 0) return -1;\n                if (!fs.name || (fs.next_entry_offset && (fs.next_entry_offset < 80 || fs.next_entry_offset >= tmp_vec.len))) { free((void *)fs.name); return -1; }",
        "libsmb2.c dir decode check",
    );
    patched = patch_once(
        &patched,
        "        struct smb2_query_info_reply *rep = command_data;\n        struct smb2_file_all_info *fs = rep->output_buffer;\n        struct smb2_stat_64 *st = stat_data->st;\n\n        if (status != SMB2_STATUS_SUCCESS) {\n                stat_data->cb(smb2, -nterror_to_errno(status),\n                       NULL, stat_data->cb_data);\n                free(stat_data);\n                return;\n        }",
        "        struct smb2_query_info_reply *rep = command_data;\n        struct smb2_file_all_info *fs = NULL;\n        struct smb2_stat_64 *st = stat_data->st;\n\n        if (status != SMB2_STATUS_SUCCESS) {\n                stat_data->cb(smb2, -nterror_to_errno(status),\n                       NULL, stat_data->cb_data);\n                free(stat_data);\n                return;\n        }\n        if (rep == NULL || rep->output_buffer == NULL) {\n                stat_data->cb(smb2, -EINVAL, NULL, stat_data->cb_data);\n                free(stat_data);\n                return;\n        }\n        fs = rep->output_buffer;",
        "libsmb2.c fstat_cb_1 null check",
    );
    patched = patch_once(
        &patched,
        "                if (smb2->sign && have_valid_session_key == 0) {",
        "                if ((smb2->sign || smb2->seal) && have_valid_session_key == 0) {",
        "libsmb2.c seal session key check",
    );
    patched = patch_once(
        &patched,
        "                if (smb2->hdr.flags & SMB2_FLAGS_SIGNED) {\n                        uint8_t signature[16] _U_;\n\n                        memcpy(&signature[0], &smb2->in.iov[1].buf[48], 16);\n                        if (smb2_calc_signature(smb2, &smb2->in.iov[1].buf[48],\n                                                &smb2->in.iov[1],\n                                                smb2->in.niov - 1) < 0) {\n                                c_data->cb(smb2, -EINVAL, NULL, c_data->cb_data);\n                                free_c_data(smb2, c_data);\n                                return;\n                        }\n                        if (memcmp(&signature[0], &smb2->in.iov[1].buf[48], 16)) {\n                                smb2_set_error(smb2, \"Wrong signature in received \"\n                                               \"PDU\");\n                                c_data->cb(smb2, -EINVAL, NULL, c_data->cb_data);\n                                free_c_data(smb2, c_data);\n                                return;\n                        }\n                }",
        "                if (smb2->hdr.flags & SMB2_FLAGS_SIGNED) {\n                        uint8_t signature[16] _U_;\n\n                        memcpy(&signature[0], &smb2->in.iov[1].buf[48], 16);\n                        if (smb2_calc_signature(smb2, &smb2->in.iov[1].buf[48],\n                                                &smb2->in.iov[1],\n                                                smb2->in.niov - 1) < 0) {\n                                c_data->cb(smb2, -EINVAL, NULL, c_data->cb_data);\n                                free_c_data(smb2, c_data);\n                                return;\n                        }\n                        if (memcmp(&signature[0], &smb2->in.iov[1].buf[48], 16)) {\n                                smb2_set_error(smb2, \"Wrong signature in received \"\n                                               \"PDU\");\n                                c_data->cb(smb2, -EINVAL, NULL, c_data->cb_data);\n                                free_c_data(smb2, c_data);\n                                return;\n                        }\n                } else if (smb2->sign) {\n                        smb2_set_error(smb2, \"Signing required but Session Setup reply was not signed\");\n                        smb2_close_context(smb2);\n                        c_data->cb(smb2, -EACCES, NULL, c_data->cb_data);\n                        free_c_data(smb2, c_data);\n                        return;\n                }",
        "libsmb2.c session_setup require signed",
    );
    patched = patch_once(
        &patched,
        "        if (smb2->seal && (smb2->dialect == SMB2_VERSION_0300 ||\n                           smb2->dialect == SMB2_VERSION_0302)) {\n                if(!(rep->capabilities & SMB2_GLOBAL_CAP_ENCRYPTION)) {\n                        smb2_set_error(smb2, \"Encryption requested but server \"\n                                       \"does not support encryption.\");\n                        smb2_close_context(smb2);\n                        c_data->cb(smb2, -ENOMEM, NULL, c_data->cb_data);\n                        free_c_data(smb2, c_data);\n                        return;\n                }\n        }",
        "        if (smb2->seal) {\n                if (smb2->dialect < SMB2_VERSION_0300 ||\n                    ((smb2->dialect == SMB2_VERSION_0300 || smb2->dialect == SMB2_VERSION_0302) &&\n                     !(rep->capabilities & SMB2_GLOBAL_CAP_ENCRYPTION)) ||\n                    (smb2->dialect >= SMB2_VERSION_0311 && smb2->cypher == 0)) {\n                        smb2_set_error(smb2, \"Encryption requested but server \"\n                                       \"does not support encryption.\");\n                        smb2_close_context(smb2);\n                        c_data->cb(smb2, -ENOMEM, NULL, c_data->cb_data);\n                        free_c_data(smb2, c_data);\n                        return;\n                }\n        }",
        "libsmb2.c negotiate encryption enforcement",
    );
    patched = patch_once(
        &patched,
        "        if (asprintf(&c_data->utf8_unc, \"\\\\\\\\%s\\\\%s\", c_data->server,\n                     c_data->share) < 0) {",
        "        const char *unc_host = c_data->server;\n        size_t unc_len = strlen(unc_host);\n        if (unc_len > 0 && unc_host[0] == '[') {\n                const char *rb = strchr(unc_host, ']');\n                if (rb != NULL) {\n                        unc_host += 1;\n                        unc_len = (size_t)(rb - unc_host);\n                }\n        } else {\n                const char *colon = strchr(unc_host, ':');\n                if (colon != NULL && strchr(colon + 1, ':') == NULL) {\n                        unc_len = (size_t)(colon - unc_host);\n                }\n        }\n        if (asprintf(&c_data->utf8_unc, \"\\\\\\\\%.*s\\\\%s\", (int)unc_len, unc_host,\n                     c_data->share) < 0) {",
        "libsmb2.c strip port from TREE_CONNECT UNC",
    );
    patched = patch_once(
        &patched,
        "        if (status && status != SMB2_STATUS_END_OF_FILE) {",
        "        if (status != SMB2_STATUS_SUCCESS) {",
        "libsmb2.c read_cb eof error check",
    );
    fs::write(out.join("libsmb2.c"), patched).unwrap();
    let private = fs::read_to_string("vendor/libsmb2/include/libsmb2-private.h").unwrap();
    let private = patch_once(
        &private,
        "struct smb2dir {",
        "struct smb2dir {\n        uint32_t entries_seen;",
        "libsmb2-private.h entries_seen",
    );
    fs::write(out.join("libsmb2-private.h"), private).unwrap();
    let query = fs::read_to_string("vendor/libsmb2/lib/smb2-cmd-query-directory.c").unwrap();
    let mut query = patch_once(
        &query,
        "uint32_t name_len;",
        "uint32_t name_len = 0;\n        if (vec->len < 80) return -1;",
        "smb2-cmd-query-directory.c vec len",
    );
    query = patch_once(
        &query,
        "if (name_len > 80 + name_len ||",
        "if ((name_len & 1) || name_len > 80 + name_len ||",
        "smb2-cmd-query-directory.c utf16 align",
    );
    query = patch_once(
        &query,
        "        if (rep->output_buffer_length &&\n            (rep->output_buffer_offset + rep->output_buffer_length > smb2->spl)) {\n                smb2_set_error(smb2, \"Output buffer extends beyond end of \"\n                               \"PDU\");\n                free(rep);\n                return -1;\n        }",
        "        if (rep->output_buffer_length &&\n            (rep->output_buffer_offset > smb2->spl || rep->output_buffer_length > smb2->spl - rep->output_buffer_offset)) {\n                smb2_set_error(smb2, \"Output buffer extends beyond end of \"\n                               \"PDU\");\n                pdu->payload = NULL;\n                free(rep);\n                return -1;\n        }",
        "smb2-cmd-query-directory.c double free 1",
    );
    query = patch_once(
        &query,
        "        if (rep->output_buffer_offset < SMB2_HEADER_SIZE +\n            (SMB2_QUERY_INFO_REPLY_SIZE & 0xfffe)) {\n                smb2_set_error(smb2, \"Output buffer overlaps with \"\n                               \"Query Dir reply header\");\n                free(rep);\n                return -1;\n        }",
        "        if (rep->output_buffer_offset < SMB2_HEADER_SIZE +\n            (SMB2_QUERY_INFO_REPLY_SIZE & 0xfffe)) {\n                smb2_set_error(smb2, \"Output buffer overlaps with \"\n                               \"Query Dir reply header\");\n                pdu->payload = NULL;\n                free(rep);\n                return -1;\n        }",
        "smb2-cmd-query-directory.c double free 2",
    );
    fs::write(out.join("smb2-cmd-query-directory.c"), query).unwrap();
    let compat = fs::read_to_string("vendor/libsmb2/lib/compat.h")
        .unwrap()
        .replace(
            "int gethostname(char* name, size_t len);",
            "#ifndef __MINGW32__\nint gethostname(char* name, size_t len);\n#endif",
        );
    fs::write(out.join("compat.h"), compat).unwrap();
    let mut build = cc::Build::new();
    build
        .include(&out)
        .include("vendor/libsmb2/lib")
        .include("vendor/libsmb2/include")
        .include("vendor/libsmb2/include/smb2")
        .define("HAVE_CONFIG_H", None)
        .define("_FILE_OFFSET_BITS", "64")
        .warnings(false)
        .flag_if_supported("-fvisibility=hidden")
        .file("src/shim.c")
        .file(out.join("libsmb2.c"))
        .file(out.join("smb2-cmd-query-directory.c"));
    if windows {
        for name in [
            "WIN32",
            "_WINDOWS",
            "WIN32_LEAN_AND_MEAN",
            "_CRT_SECURE_NO_WARNINGS",
            "NEED_GETLOGIN_R",
            "NEED_GETPID",
            "NEED_RANDOM",
            "NEED_SRANDOM",
        ] {
            build.define(name, None);
        }
        if target.ends_with("gnu") {
            build.define("_ASPRINTF_H_", None);
        }
        build.define("_U_", "");
        println!("cargo:rustc-link-lib=ws2_32");
        println!("cargo:rustc-link-lib=advapi32");
    } else {
        build.define("_U_", "__attribute__((unused))");
    }
    for entry in fs::read_dir("vendor/libsmb2/lib").unwrap() {
        let path = entry.unwrap().path();
        if path.extension().is_some_and(|e| e == "c")
            && !matches!(
                path.file_name().unwrap().to_str().unwrap(),
                "libsmb2.c" | "smb2-cmd-query-directory.c" | "krb5-wrapper.c"
            )
        {
            let copied = out.join(path.file_name().unwrap());
            let file_name = path.file_name().unwrap().to_str().unwrap();
            if file_name == "socket.c" {
                let source = fs::read_to_string(&path).unwrap();
                let mut patched = patch_once(
                    &source,
                    "smb2->spl = be32toh(smb2->spl);",
                    "smb2->spl = be32toh(smb2->spl);\n                if (smb2->spl < 64 || smb2->spl > 8 * 1024 * 1024) { smb2_set_error(smb2, \"SMB packet exceeds client limits\"); return -1; }",
                    "socket.c spl cap",
                );
                patched = patch_once(
                    &patched,
                    "                        smb2_add_iovector(smb2, &smb2->in,\n                                          malloc(len),\n                                          len, free);",
                    "                        void *trfm_buf = malloc(len);\n                        if (trfm_buf == NULL) { smb2_set_error(smb2, \"Failed to allocate transform buffer\"); return -1; }\n                        smb2_add_iovector(smb2, &smb2->in,\n                                          trfm_buf,\n                                          len, free);",
                    "socket.c trfm malloc check",
                );
                patched = patch_once(
                    &patched,
                    "                if (smb2_decode_header(smb2, &smb2->in.iov[smb2->in.niov - 1],\n                                       &smb2->hdr) != 0) {\n                        smb2_set_error(smb2, \"Failed to decode smb2 \"\n                                       \"header: %s\", smb2_get_error(smb2));\n                        return -1;\n                }",
                    "                if (smb2_decode_header(smb2, &smb2->in.iov[smb2->in.niov - 1],\n                                       &smb2->hdr) != 0) {\n                        smb2_set_error(smb2, \"Failed to decode smb2 \"\n                                       \"header: %s\", smb2_get_error(smb2));\n                        return -1;\n                }\n                if (smb2->seal && !smb2->enc &&\n                    smb2->hdr.command != SMB2_NEGOTIATE &&\n                    smb2->hdr.command != SMB2_SESSION_SETUP) {\n                        smb2_set_error(smb2, \"Encryption required but received unencrypted PDU\");\n                        return -1;\n                }",
                    "socket.c seal plaintext reject",
                );
                patched = patch_once(
                    &patched,
                    "                        if (len > 0) {\n                                smb2->recv_state = SMB2_RECV_VARIABLE;\n                                smb2_add_iovector(smb2, &smb2->in,\n                                                  malloc(len),\n                                                  len, free);\n                                goto read_more_data;\n                        }",
                    "                        if (len > 0) {\n                                if (len > (int)smb2->spl) {\n                                        smb2_set_error(smb2, \"Variable payload exceeds PDU size\");\n                                        return -1;\n                                }\n                                void *var_buf = malloc(len);\n                                if (var_buf == NULL) {\n                                        smb2_set_error(smb2, \"Failed to allocate variable payload\");\n                                        return -1;\n                                }\n                                smb2->recv_state = SMB2_RECV_VARIABLE;\n                                smb2_add_iovector(smb2, &smb2->in,\n                                                  var_buf,\n                                                  len, free);\n                                goto read_more_data;\n                        }",
                    "socket.c variable malloc bounds",
                );
                patched = patch_once(
                    &patched,
                    "                if (len > 0) {\n                        /* Add padding before the next PDU */\n                        smb2->recv_state = SMB2_RECV_PAD;\n                        smb2_add_iovector(smb2, &smb2->in,\n                                          malloc(len),\n                                          len, free);\n                        goto read_more_data;\n                }",
                    "                if (len > 0) {\n                        if (len > (int)smb2->spl) {\n                                smb2_set_error(smb2, \"Padding exceeds PDU size\");\n                                return -1;\n                        }\n                        void *pad_buf = malloc(len);\n                        if (pad_buf == NULL) {\n                                smb2_set_error(smb2, \"Failed to allocate padding\");\n                                return -1;\n                        }\n                        /* Add padding before the next PDU */\n                        smb2->recv_state = SMB2_RECV_PAD;\n                        smb2_add_iovector(smb2, &smb2->in,\n                                          pad_buf,\n                                          len, free);\n                        goto read_more_data;\n                }",
                    "socket.c fixed pad malloc bounds",
                );
                patched = patch_once(
                    &patched,
                    "                if (len > 0) {\n                        /* Add padding before the next PDU */\n                        smb2->recv_state = SMB2_RECV_PAD;\n                        smb2_add_iovector(smb2, &smb2->in,\n                                          malloc(len),\n                                          len, free);\n                        goto read_more_data;\n                }",
                    "                if (len > 0) {\n                        if (len > (int)smb2->spl) {\n                                smb2_set_error(smb2, \"Padding exceeds PDU size\");\n                                return -1;\n                        }\n                        void *pad_buf = malloc(len);\n                        if (pad_buf == NULL) {\n                                smb2_set_error(smb2, \"Failed to allocate padding\");\n                                return -1;\n                        }\n                        /* Add padding before the next PDU */\n                        smb2->recv_state = SMB2_RECV_PAD;\n                        smb2_add_iovector(smb2, &smb2->in,\n                                          pad_buf,\n                                          len, free);\n                        goto read_more_data;\n                }",
                    "socket.c variable pad malloc bounds",
                );
                patched = patch_once(
                    &patched,
                    "        if (smb2->sign &&\n            (smb2->hdr.flags & SMB2_FLAGS_SIGNED) &&\n            (smb2->hdr.command != SMB2_SESSION_SETUP) ) {",
                    "        if (smb2->sign &&\n            !smb2->enc &&\n            (smb2->hdr.command != SMB2_NEGOTIATE) &&\n            (smb2->hdr.command != SMB2_SESSION_SETUP)) {\n                if (!(smb2->hdr.flags & SMB2_FLAGS_SIGNED)) {\n                        smb2_set_error(smb2, \"Signing required but received unsigned PDU\");\n                        return -1;\n                }",
                    "socket.c require signed enforcement",
                );
                patched = patch_once(
                    &patched,
                    "                if (count == -1) {\n                        if (errno == EAGAIN || errno == EWOULDBLOCK) {\n                                return 0;\n                        }",
                    "                if (count == -1) {\n#ifdef _WIN32\n                        if (WSAGetLastError() == WSAEWOULDBLOCK || errno == EAGAIN || errno == EWOULDBLOCK) {\n                                return 0;\n                        }\n#else\n                        if (errno == EAGAIN || errno == EWOULDBLOCK) {\n                                return 0;\n                        }\n#endif",
                    "socket.c windows writev EWOULDBLOCK",
                );
                patched = patch_once(
                    &patched,
                    "#ifndef _MSC_VER\n                  && errno != EINPROGRESS) {\n#else\n                  && WSAGetLastError() != WSAEWOULDBLOCK) {\n#endif",
                    "#ifndef _WIN32\n                  && errno != EINPROGRESS) {\n#else\n                  && WSAGetLastError() != WSAEWOULDBLOCK) {\n#endif",
                    "socket.c windows-gnu connect WSAEWOULDBLOCK",
                );
                fs::write(&copied, patched).unwrap();
            } else if file_name == "smb2-cmd-read.c" {
                let source = fs::read_to_string(&path).unwrap();
                let patched = patch_once(
                    &source,
                    "        return rep->data_length;\n}",
                    "        if (rep->data_length > smb2->spl || rep->data_offset > smb2->spl - rep->data_length) {\n                smb2_set_error(smb2, \"Read data exceeds PDU size\");\n                pdu->payload = NULL;\n                free(rep);\n                return -1;\n        }\n        return rep->data_length;\n}",
                    "smb2-cmd-read.c data_length bounds",
                );
                fs::write(&copied, patched).unwrap();
            } else if file_name == "smb2-cmd-create.c" {
                let source = fs::read_to_string(&path).unwrap();
                let patched = patch_once(
                    &source,
                    "        return IOV_OFFSET + rep->create_context_length;\n}",
                    "        if (rep->create_context_offset > smb2->spl || rep->create_context_length > smb2->spl - rep->create_context_offset) {\n                smb2_set_error(smb2, \"Create context exceeds PDU size\");\n                pdu->payload = NULL;\n                free(rep);\n                return -1;\n        }\n        return IOV_OFFSET + rep->create_context_length;\n}",
                    "smb2-cmd-create.c context bounds",
                );
                fs::write(&copied, patched).unwrap();
            } else if file_name == "init.c" {
                let source = fs::read_to_string(&path).unwrap();
                let mut patched = patch_once(
                    &source,
                    "        smb2_set_password_from_file(smb2);",
                    "        /* Ambient NTLM_USER_FILE credential discovery disabled by ocp-smb. */",
                    "init.c disable NTLM_USER_FILE",
                );
                patched = patch_once(
                    &patched,
                    "        static int ctr;\n\n        srandom((unsigned)time(NULL) ^ getpid() ^ ctr++);",
                    "        extern void ocp_smb_random_bytes(uint8_t *buf, size_t len);\n        uint32_t guid_rand = 0;",
                    "init.c remove unsafe srandom",
                );
                patched = patch_once(
                    &patched,
                    "        for (i = 0; i < 8; i++) {\n                smb2->client_challenge[i] = random() & 0xff;\n        }\n        for (i = 0; i < SMB2_SALT_SIZE; i++) {\n                smb2->salt[i] = random() & 0xff;\n        }\n\n        snprintf(smb2->client_guid, 16, \"libsmb2-%d\", (int)random());",
                    "        ocp_smb_random_bytes((uint8_t *)smb2->client_challenge, 8);\n        ocp_smb_random_bytes((uint8_t *)smb2->salt, SMB2_SALT_SIZE);\n        ocp_smb_random_bytes((uint8_t *)&guid_rand, sizeof(guid_rand));\n        snprintf(smb2->client_guid, 16, \"libsmb2-%08x\", guid_rand);",
                    "init.c use CSPRNG for challenge/salt/guid",
                );
                fs::write(&copied, patched).unwrap();
            } else if file_name == "smb3-seal.c" {
                let source = fs::read_to_string(&path).unwrap();
                let patched = patch_once(
                    &source,
                    "        for (i = 20; i < 31; i++) {\n                pdu->crypt[i] = random()&0xff;\n        }",
                    "        extern void ocp_smb_random_bytes(uint8_t *buf, size_t len);\n        ocp_smb_random_bytes(&pdu->crypt[20], 11);",
                    "smb3-seal.c use CSPRNG for AES-CCM nonce",
                );
                fs::write(&copied, patched).unwrap();
            } else {
                fs::copy(path, &copied).unwrap();
            }
            build.file(copied);
        }
    }
    build.compile("ocp_smb2");
    println!("cargo:rerun-if-changed=vendor");
    println!("cargo:rerun-if-changed=src/shim.c");
}
