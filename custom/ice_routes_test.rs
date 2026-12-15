//! A separate test process keeps the process-wide route callback isolated.
use std::{collections::HashMap, net::UdpSocket as Socket, sync::Arc, time::Duration};
use tokio::{net::UdpSocket, sync::mpsc, time::timeout};
use webrtc::{
    ice::{
        agent::{agent_config::AgentConfig, agent_gather::set_srflx_routes, Agent},
        candidate::{Candidate, CandidateType},
        network_type::NetworkType,
        url::Url,
    },
    stun::{
        message::{Message, BINDING_SUCCESS},
        xoraddr::XorMappedAddress,
    },
    util::Conn,
};

async fn peer(url: Url) -> (Agent, Arc<dyn Candidate + Send + Sync>) {
    let agent = Agent::new(AgentConfig {
        urls: vec![url],
        network_types: vec![NetworkType::Udp4],
        candidate_types: vec![CandidateType::ServerReflexive],
        ..Default::default()
    })
    .await
    .unwrap();
    let (tx, mut rx) = mpsc::unbounded_channel();
    agent.on_candidate(Box::new(move |c| {
        let _ = tx.send(c);
        Box::pin(async {})
    }));
    agent.gather_candidates().unwrap();
    let c = timeout(Duration::from_secs(2), rx.recv())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    let port = c.get_conn().unwrap().local_addr().unwrap().port();
    assert_eq!(c.port(), port);
    (agent, c)
}

static SILENT: std::sync::OnceLock<std::net::SocketAddr> = std::sync::OnceLock::new();

#[tokio::test]
async fn silent_physical_route_and_a_lost_first_stun_request_still_allow_direct_udp() {
    let server = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let url = Url::parse_url(&format!("stun:{}", server.local_addr().unwrap())).unwrap();
    let silent = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    SILENT.set(silent.local_addr().unwrap()).unwrap();
    set_srflx_routes(|| {
        vec![Arc::new(|_, _| {
            Some(Box::pin(async {
                // Binding succeeds, but no STUN response can arrive on this route.
                let socket = Socket::bind("127.0.0.1:0").unwrap();
                socket.set_nonblocking(true).unwrap();
                let silent = *SILENT.get().unwrap();
                Some((socket, silent))
            }))
        })]
    });
    let responder = tokio::spawn(async move {
        let mut buf = [0; 512];
        let mut first = HashMap::new();
        let mut answered = std::collections::HashSet::new();
        while answered.len() < 2 {
            let (n, src) = server.recv_from(&mut buf).await.unwrap();
            let Some(original) = first.insert(src, buf[..n].to_vec()) else {
                continue;
            };
            assert_eq!(original, buf[..n], "STUN retry must reuse the transaction");
            assert!(answered.insert(src), "a completed path retried");
            let mut request = Message::new();
            request.raw = buf[..n].to_vec();
            request.decode().unwrap();
            let mut reply = Message::new();
            reply
                .build(&[
                    Box::new(request),
                    Box::new(BINDING_SUCCESS),
                    Box::new(XorMappedAddress {
                        ip: src.ip(),
                        port: src.port(),
                    }),
                ])
                .unwrap();
            let mut stale = reply.raw.clone();
            stale[27] ^= 1;
            silent.send_to(&stale, src).await.unwrap();
            stale[8] ^= 1;
            server.send_to(&stale, src).await.unwrap();
            server.send_to(&reply.raw, src).await.unwrap();
        }
    });
    let ((a, ca), (b, cb)) = tokio::join!(peer(url.clone()), peer(url));
    responder.await.unwrap();
    a.add_remote_candidate(&cb).unwrap();
    b.add_remote_candidate(&ca).unwrap();
    let (au, ap) = a.get_local_user_credentials().await;
    let (bu, bp) = b.get_local_user_credentials().await;
    let (_txa, ra) = mpsc::channel(1);
    let (_txb, rb) = mpsc::channel(1);
    timeout(Duration::from_secs(4), async {
        let (ac, bc) = tokio::try_join!(a.dial(ra, bu, bp), b.accept(rb, au, ap)).unwrap();
        let mut got = [0; 4];
        ac.send(b"ping").await.unwrap();
        assert_eq!(bc.recv(&mut got).await.unwrap(), 4);
        assert_eq!(&got, b"ping");
        bc.send(b"pong").await.unwrap();
        assert_eq!(ac.recv(&mut got).await.unwrap(), 4);
        assert_eq!(&got, b"pong");
    })
    .await
    .unwrap();
    a.close().await.unwrap();
    b.close().await.unwrap();
}
