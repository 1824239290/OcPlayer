#[path = "../../../tests/support/smb_fixture.rs"]
mod fixture;
use ocp_smb::{Credential, Error, Provider};
fn credential() -> Credential {
    Credential::Password {
        username: "user".into(),
        password: "fixture-password".into(),
        domain: "FIXTURE".into(),
        require_signing: true,
        require_encryption: false,
    }
}

#[test]
fn parallel_context_creation_and_retirement_remain_independent() {
    let Some(f) = fixture::SmbFixture::start() else {
        return;
    };
    let provider = Provider::new(f.config["root"].as_str().unwrap(), credential()).unwrap();
    let mut threads = Vec::new();
    for _ in 0..8 {
        let provider = provider.clone();
        threads.push(std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap();
            runtime.block_on(async move {
                for _ in 0..3 {
                    let entries = provider.list("Movies").await.unwrap();
                    let mut reader = provider
                        .open(&entries[0].relative_path, None)
                        .await
                        .unwrap();
                    assert_eq!(
                        reader.read_at(0, 8).await.unwrap(),
                        (0..8).collect::<Vec<u8>>()
                    );
                }
            });
        }));
    }
    for thread in threads {
        thread.join().unwrap();
    }
}

#[tokio::test]
async fn authentication_special_paths_and_independent_large_reads() {
    let Some(f) = fixture::SmbFixture::start() else {
        return;
    };
    let root = f.config["root"].as_str().unwrap();
    let p = Provider::new(&root.replace("127.0.0.1", "localhost"), credential()).unwrap();
    let entries = p.list("Movies").await.unwrap();
    assert_eq!(entries.len(), 1);
    let relative = &entries[0].relative_path;
    assert_eq!(relative, "Movies/中文 100% # & (2020).mkv");
    assert_eq!(entries[0].size, f.config["size"].as_i64().unwrap());
    let snapshot = p.probe(relative).await.unwrap();
    assert_eq!(snapshot.size, entries[0].size as u64);
    let mut readers = Vec::new();
    for _ in 0..4 {
        readers.push(p.open(relative, Some(&snapshot)).await.unwrap());
    }
    let offset = 4 * 1024_u64.pow(3) - 16;
    let mut tasks = tokio::task::JoinSet::new();
    for mut r in readers {
        tasks.spawn(async move { r.read_at(offset, 32).await.unwrap() });
    }
    while let Some(r) = tasks.join_next().await {
        assert_eq!(
            r.unwrap(),
            (offset..offset + 32)
                .map(|i| (i % 251) as u8)
                .collect::<Vec<_>>()
        );
    }
    assert!(
        Provider::new(f.config["guestRoot"].as_str().unwrap(), Credential::Guest)
            .unwrap()
            .list("")
            .await
            .is_ok()
    );
}

#[tokio::test]
async fn errors_and_file_replacement_never_join_different_content() {
    let Some(f) = fixture::SmbFixture::start() else {
        return;
    };
    let root = f.config["root"].as_str().unwrap();
    let mut bad = credential();
    if let Credential::Password { password, .. } = &mut bad {
        *password = "wrong".into();
    }
    assert_eq!(
        Provider::new(root, bad)
            .unwrap()
            .list("")
            .await
            .unwrap_err(),
        Error::Unauthorized
    );
    assert_eq!(
        Provider::new(&root.replace("Media/", "Missing/"), credential())
            .unwrap()
            .list("")
            .await
            .unwrap_err(),
        Error::ShareMissing
    );
    let p = Provider::new(root, credential()).unwrap();
    assert_eq!(p.list("Missing").await.unwrap_err(), Error::NotFound);
    assert_eq!(p.list("Denied").await.unwrap_err(), Error::Permission);
    let mut encrypted = credential();
    if let Credential::Password {
        require_encryption, ..
    } = &mut encrypted
    {
        *require_encryption = true;
    }
    assert!(
        Provider::new(root, encrypted)
            .unwrap()
            .list("")
            .await
            .is_err(),
        "SMB2 fixture must not silently satisfy required SMB3 encryption"
    );
    let path = "Movies/中文 100% # & (2020).mkv";
    let mut reader = p.open(path, None).await.unwrap();
    let snapshot = reader.snapshot.clone();
    let file = std::fs::OpenOptions::new()
        .write(true)
        .open(std::path::Path::new(f.config["directory"].as_str().unwrap()).join(path))
        .unwrap();
    file.set_len(snapshot.size + 1).unwrap();
    assert_eq!(reader.read_at(0, 1).await.unwrap_err(), Error::Changed);
    assert!(matches!(
        p.open(path, Some(&snapshot)).await,
        Err(Error::Changed)
    ));
}

#[tokio::test]
async fn cancellation_closes_pending_protocol_socket() {
    use tokio::io::AsyncReadExt;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let p = Provider::new(
        &format!("smb://{}/Media/", listener.local_addr().unwrap()),
        Credential::Guest,
    )
    .unwrap();
    let reading = async {
        assert!(
            tokio::time::timeout(std::time::Duration::from_millis(100), p.list(""))
                .await
                .is_err()
        );
    };
    let accepted = async {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut bytes = Vec::new();
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(2),
            socket.read_to_end(&mut bytes),
        )
        .await
        .unwrap();
        assert!(
            result.is_ok() || result.unwrap_err().kind() == std::io::ErrorKind::ConnectionReset
        );
        assert!(!bytes.is_empty());
    };
    tokio::join!(reading, accepted);
}

fn smb2_frame(payload: &[u8]) -> Vec<u8> {
    let mut framed = Vec::with_capacity(4 + payload.len());
    framed.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    framed.extend_from_slice(payload);
    framed
}

fn smb2_header(
    command: u16,
    status: u32,
    flags: u32,
    next_command: u32,
    message_id: u64,
    session_id: u64,
) -> [u8; 64] {
    let mut hdr = [0u8; 64];
    hdr[0..4].copy_from_slice(b"\xfeSMB");
    hdr[4..6].copy_from_slice(&64u16.to_le_bytes()); // StructureSize
    hdr[8..12].copy_from_slice(&status.to_le_bytes());
    hdr[12..14].copy_from_slice(&command.to_le_bytes());
    hdr[14..16].copy_from_slice(&1u16.to_le_bytes()); // CreditResponse
    hdr[16..20].copy_from_slice(&flags.to_le_bytes());
    hdr[20..24].copy_from_slice(&next_command.to_le_bytes());
    hdr[24..32].copy_from_slice(&message_id.to_le_bytes());
    hdr[40..48].copy_from_slice(&session_id.to_le_bytes());
    hdr
}

async fn read_smb_request(socket: &mut tokio::net::TcpStream) -> Option<(u16, u64)> {
    use tokio::io::AsyncReadExt;
    let mut spl = [0u8; 4];
    socket.read_exact(&mut spl).await.ok()?;
    let len = u32::from_be_bytes(spl) as usize;
    let mut body = vec![0u8; len];
    socket.read_exact(&mut body).await.ok()?;
    if body.len() < 64 {
        return None;
    }
    let command = u16::from_le_bytes([body[12], body[13]]);
    let message_id = u64::from_le_bytes(body[24..32].try_into().unwrap());
    Some((command, message_id))
}

#[tokio::test]
async fn rejects_pre_session_compound_oplock_break_packets() {
    use tokio::io::AsyncWriteExt;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let p = Provider::new(
        &format!("smb://{}/Media/", listener.local_addr().unwrap()),
        Credential::Guest,
    )
    .unwrap();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let _ = read_smb_request(&mut socket).await;
        // Chain 160 OPLOCK_BREAK notifications (> SMB2_MAX_VECTORS / 2) before session setup.
        let mut compound = Vec::new();
        let count = 160usize;
        for i in 0..count {
            let next = if i + 1 < count { 88u32 } else { 0u32 };
            let hdr = smb2_header(0x0012, 0, 0x0000_0001, next, u64::MAX, 0);
            let mut body = [0u8; 24];
            body[0..2].copy_from_slice(&24u16.to_le_bytes());
            compound.extend_from_slice(&hdr);
            compound.extend_from_slice(&body);
        }
        let _ = socket.write_all(&smb2_frame(&compound)).await;
    });
    assert!(p.list("").await.is_err());
    server.await.unwrap();
}

#[tokio::test]
async fn handles_64_byte_status_pending_packet_without_oob_read() {
    use tokio::io::AsyncWriteExt;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let p = Provider::new(
        &format!("smb://{}/Media/", listener.local_addr().unwrap()),
        Credential::Guest,
    )
    .unwrap();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let Some((cmd, mid)) = read_smb_request(&mut socket).await else {
            return;
        };
        // Exact 64-byte header with SMB2_STATUS_PENDING (0x00000103) and zero body bytes.
        let hdr = smb2_header(cmd, 0x0000_0103, 0x0000_0003, 0, mid, 0);
        let _ = socket.write_all(&smb2_frame(&hdr)).await;
        let _ = socket.shutdown().await;
    });
    assert!(p.list("").await.is_err());
    server.await.unwrap();
}

#[tokio::test]
async fn rejects_smb2_session_encrypt_flag_bypass_and_zero_keys() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let p = Provider::new(
        &format!("smb://{}/Media/", listener.local_addr().unwrap()),
        credential(),
    )
    .unwrap();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        // 1. NEGOTIATE -> SMB 2.10 with signing enabled, no SMB3 encryption.
        let (cmd, mid) = read_smb_request(&mut socket).await.expect("negotiate");
        assert_eq!(cmd, 0x0000);
        let mut neg = Vec::new();
        neg.extend_from_slice(&smb2_header(0x0000, 0, 0x0000_0001, 0, mid, 0));
        let mut neg_body = [0u8; 64];
        neg_body[0..2].copy_from_slice(&65u16.to_le_bytes()); // StructureSize
        neg_body[2..4].copy_from_slice(&0x0001u16.to_le_bytes()); // SecurityMode: SIGNING_ENABLED
        neg_body[4..6].copy_from_slice(&0x0210u16.to_le_bytes()); // Dialect: SMB 2.10
        neg_body[28..32].copy_from_slice(&65536u32.to_le_bytes()); // MaxTransactSize
        neg_body[32..36].copy_from_slice(&65536u32.to_le_bytes()); // MaxReadSize
        neg_body[36..40].copy_from_slice(&65536u32.to_le_bytes()); // MaxWriteSize
        neg_body[56..58].copy_from_slice(&128u16.to_le_bytes()); // SecurityBufferOffset
        neg.extend_from_slice(&neg_body);
        socket.write_all(&smb2_frame(&neg)).await.unwrap();

        // 2. SESSION_SETUP (Type 1) -> MORE_PROCESSING_REQUIRED with minimal NTLM Type 2 challenge.
        let (cmd, mid) = read_smb_request(&mut socket)
            .await
            .expect("session setup 1");
        assert_eq!(cmd, 0x0001);
        let mut ntlm_challenge = vec![0u8; 56];
        ntlm_challenge[0..8].copy_from_slice(b"NTLMSSP\0");
        ntlm_challenge[8..12].copy_from_slice(&2u32.to_le_bytes()); // Type 2 Challenge
        ntlm_challenge[20..24].copy_from_slice(&0x0008_8205u32.to_le_bytes()); // NegotiateFlags (NTLMv2 + Unicode + NTLM)
        ntlm_challenge[24..32].copy_from_slice(&[1, 2, 3, 4, 5, 6, 7, 8]); // ServerChallenge
        let mut ss1 = Vec::new();
        ss1.extend_from_slice(&smb2_header(0x0001, 0xC000_0016, 0x0000_0001, 0, mid, 1));
        let mut ss1_body = [0u8; 8];
        ss1_body[0..2].copy_from_slice(&9u16.to_le_bytes()); // StructureSize
        ss1_body[4..6].copy_from_slice(&72u16.to_le_bytes()); // SecurityBufferOffset
        ss1_body[6..8].copy_from_slice(&(ntlm_challenge.len() as u16).to_le_bytes());
        ss1.extend_from_slice(&ss1_body);
        ss1.extend_from_slice(&ntlm_challenge);
        socket.write_all(&smb2_frame(&ss1)).await.unwrap();

        // 3. SESSION_SETUP (Type 3) -> unsigned STATUS_SUCCESS with SMB2_SESSION_FLAG_IS_ENCRYPT_DATA (0x0004).
        let (cmd, mid) = read_smb_request(&mut socket)
            .await
            .expect("session setup 2");
        assert_eq!(cmd, 0x0001);
        let mut ss2 = Vec::new();
        ss2.extend_from_slice(&smb2_header(0x0001, 0, 0x0000_0001, 0, mid, 1));
        let mut ss2_body = [0u8; 8];
        ss2_body[0..2].copy_from_slice(&9u16.to_le_bytes()); // StructureSize
        ss2_body[2..4].copy_from_slice(&0x0004u16.to_le_bytes()); // SMB2_SESSION_FLAG_IS_ENCRYPT_DATA
        ss2_body[4..6].copy_from_slice(&72u16.to_le_bytes());
        ss2.extend_from_slice(&ss2_body);
        socket.write_all(&smb2_frame(&ss2)).await.unwrap();

        // Client must close immediately and never send a TREE_CONNECT or encrypted transform PDU.
        let mut extra = [0u8; 16];
        let n = tokio::time::timeout(std::time::Duration::from_secs(2), socket.read(&mut extra))
            .await
            .unwrap()
            .unwrap_or(0);
        assert_eq!(
            n, 0,
            "client must reject SMB 2.x IS_ENCRYPT_DATA and send no follow-up PDU"
        );
    });
    assert!(p.list("").await.is_err());
    server.await.unwrap();
}

#[tokio::test]
async fn rejects_unsigned_smb3_session_setup_when_encryption_required() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut cred = credential();
    if let Credential::Password {
        require_encryption, ..
    } = &mut cred
    {
        *require_encryption = true;
    }
    let p = Provider::new(
        &format!("smb://{}/Media/", listener.local_addr().unwrap()),
        cred,
    )
    .unwrap();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        // 1. NEGOTIATE -> SMB 3.00 with SMB2_GLOBAL_CAP_ENCRYPTION (0x0000_0040)
        let (cmd, mid) = read_smb_request(&mut socket).await.expect("negotiate");
        assert_eq!(cmd, 0x0000);
        let mut neg = Vec::new();
        neg.extend_from_slice(&smb2_header(0x0000, 0, 0x0000_0001, 0, mid, 0));
        let mut neg_body = [0u8; 64];
        neg_body[0..2].copy_from_slice(&65u16.to_le_bytes());
        neg_body[2..4].copy_from_slice(&0x0001u16.to_le_bytes()); // SIGNING_ENABLED
        neg_body[4..6].copy_from_slice(&0x0300u16.to_le_bytes()); // SMB 3.00
        neg_body[24..28].copy_from_slice(&0x0000_0040u32.to_le_bytes()); // SMB2_GLOBAL_CAP_ENCRYPTION
        neg_body[28..32].copy_from_slice(&65536u32.to_le_bytes());
        neg_body[32..36].copy_from_slice(&65536u32.to_le_bytes());
        neg_body[36..40].copy_from_slice(&65536u32.to_le_bytes());
        neg_body[56..58].copy_from_slice(&128u16.to_le_bytes());
        neg.extend_from_slice(&neg_body);
        socket.write_all(&smb2_frame(&neg)).await.unwrap();

        // 2. SESSION_SETUP (Type 1) -> Type 2 challenge
        let (cmd, mid) = read_smb_request(&mut socket)
            .await
            .expect("session setup 1");
        assert_eq!(cmd, 0x0001);
        let mut ntlm_challenge = vec![0u8; 56];
        ntlm_challenge[0..8].copy_from_slice(b"NTLMSSP\0");
        ntlm_challenge[8..12].copy_from_slice(&2u32.to_le_bytes());
        ntlm_challenge[20..24].copy_from_slice(&0x0008_8205u32.to_le_bytes());
        ntlm_challenge[24..32].copy_from_slice(&[9, 8, 7, 6, 5, 4, 3, 2]);
        let mut ss1 = Vec::new();
        ss1.extend_from_slice(&smb2_header(0x0001, 0xC000_0016, 0x0000_0001, 0, mid, 2));
        let mut ss1_body = [0u8; 8];
        ss1_body[0..2].copy_from_slice(&9u16.to_le_bytes());
        ss1_body[4..6].copy_from_slice(&72u16.to_le_bytes());
        ss1_body[6..8].copy_from_slice(&(ntlm_challenge.len() as u16).to_le_bytes());
        ss1.extend_from_slice(&ss1_body);
        ss1.extend_from_slice(&ntlm_challenge);
        socket.write_all(&smb2_frame(&ss1)).await.unwrap();

        // 3. SESSION_SETUP (Type 3) -> unsigned STATUS_SUCCESS
        let (cmd, mid) = read_smb_request(&mut socket)
            .await
            .expect("session setup 2");
        assert_eq!(cmd, 0x0001);
        let mut ss2 = Vec::new();
        ss2.extend_from_slice(&smb2_header(0x0001, 0, 0x0000_0001, 0, mid, 2));
        let mut ss2_body = [0u8; 8];
        ss2_body[0..2].copy_from_slice(&9u16.to_le_bytes());
        ss2_body[2..4].copy_from_slice(&0x0004u16.to_le_bytes()); // IS_ENCRYPT_DATA
        ss2_body[4..6].copy_from_slice(&72u16.to_le_bytes());
        ss2.extend_from_slice(&ss2_body);
        socket.write_all(&smb2_frame(&ss2)).await.unwrap();

        let mut extra = [0u8; 16];
        let n = tokio::time::timeout(std::time::Duration::from_secs(2), socket.read(&mut extra))
            .await
            .unwrap()
            .unwrap_or(0);
        assert_eq!(
            n, 0,
            "client must reject unsigned final SESSION_SETUP under required encryption"
        );
    });
    assert!(p.list("").await.is_err());
    server.await.unwrap();
}
