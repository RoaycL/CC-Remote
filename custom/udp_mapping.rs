// The native protocol carries a single port. Hand off the descriptor that
// actually obtained that mapping, never just the first NIC that could bind.
use super::{oneshot, test_udp_uat, tokio, Arc, Mutex, SocketAddr, UdpSocket};
use hbb_common::{
    futures::{stream::FuturesUnordered, FutureExt, StreamExt},
    md_egress::{self, PunchRoute},
};

type Socket = Arc<UdpSocket>;
type Measurement = (Socket, SocketAddr, u16);
pub(super) type Mapping = Arc<Mutex<Option<(Socket, u16)>>>;

async fn probe(socket: Socket, server: SocketAddr) -> Option<Measurement> {
    let port = Arc::new(Mutex::new(0));
    // This probe is owned by the race. Dropping the race also stops all
    // outstanding sends, reads and alternate DNS lookups.
    let (_stop, rx) = oneshot::channel();
    test_udp_uat(socket.clone(), server, port.clone(), rx)
        .await
        .ok()?;
    let port = *port.lock().unwrap();
    (port != 0).then_some((socket, server, port))
}

async fn first(
    socket: Socket,
    server: SocketAddr,
    routes: Vec<PunchRoute<'_>>,
) -> Option<Measurement> {
    let mut attempts = FuturesUnordered::new();
    attempts.push(probe(socket, server).boxed());
    for route in routes {
        attempts.push(
            async move {
                let (socket, target) = route.await?;
                probe(Arc::new(socket), target).await
            }
            .boxed(),
        );
    }
    while let Some(result) = attempts.next().await {
        if result.is_some() {
            return result;
        }
    }
    None
}

pub(super) async fn gather(
    host: &str,
    socket: Socket,
    server: SocketAddr,
    result: Mapping,
    stop: oneshot::Receiver<()>,
) {
    let routes = md_egress::punch_routes(host, server);
    tokio::select! {
        _ = stop => {}
        mapped = first(socket, server, routes) => {
            if let Some((socket, _, port)) = mapped {
                *result.lock().unwrap() = Some((socket, port));
            }
        }
    }
}

pub(crate) async fn answer(host: &str, socket: Socket, server: SocketAddr) -> (Socket, SocketAddr) {
    let routes = md_egress::punch_routes(host, server);
    if routes.is_empty() {
        return (socket, server);
    }
    if !crate::md_account_gate::configured(host) {
        // Third-party servers need not implement the built-in UDP NAT test.
        for route in routes {
            if let Some((bound, addr)) = route.await {
                return (Arc::new(bound), addr);
            }
        }
    } else if let Ok(Some((winner, addr, _))) = tokio::time::timeout(
        super::Client::UDP_NAT_TEST_GRACE,
        first(socket.clone(), server, routes),
    )
    .await
    {
        return (winner, addr);
    }
    (socket, server)
}

#[cfg(test)]
mod tests {
    use super::*;
    use hbb_common::{
        protobuf::Message,
        rendezvous_proto::{rendezvous_message, RendezvousMessage, TestNatResponse},
    };

    #[tokio::test]
    async fn native_punch_reuses_the_socket_that_got_the_valid_reply() {
        let rendezvous = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let wrong = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        for prefer_extra in [true, false] {
            let system = Arc::new(UdpSocket::bind("127.0.0.1:0").await.unwrap());
            let extra = UdpSocket::bind("127.0.0.1:0").await.unwrap();
            let server = rendezvous.local_addr().unwrap();
            let active = if prefer_extra { &extra } else { &*system }
                .local_addr()
                .unwrap();
            let probe = first(
                system,
                server,
                vec![Box::pin(async move { Some((extra, server)) })],
            );
            let responder = async {
                let mut data = [0; 256];
                let mut seen = 0;
                loop {
                    let (n, source) = rendezvous.recv_from(&mut data).await.unwrap();
                    assert!(matches!(
                        RendezvousMessage::parse_from_bytes(&data[..n])
                            .unwrap()
                            .union,
                        Some(rendezvous_message::Union::TestNatRequest(_))
                    ));
                    if source == active {
                        seen += 1;
                    }
                    let (from, port) = match (source == active, seen) {
                        (true, 1) => (&wrong, 43210),
                        (true, 2) => (&rendezvous, 65537),
                        (true, _) => (&rendezvous, 54321),
                        _ => continue,
                    };
                    let mut msg = RendezvousMessage::new();
                    msg.set_test_nat_response(TestNatResponse {
                        port,
                        ..Default::default()
                    });
                    from.send_to(&msg.write_to_bytes().unwrap(), source)
                        .await
                        .unwrap();
                    if seen == 3 {
                        break;
                    }
                }
            };
            tokio::time::timeout(std::time::Duration::from_secs(1), async {
                let (winner, _) = tokio::join!(probe, responder);
                let (winner, target, port) = winner.unwrap();
                assert_eq!((target, port), (server, 54321));
                winner
                    .send_to(b"punch", wrong.local_addr().unwrap())
                    .await
                    .unwrap();
                let mut data = [0; 8];
                assert_eq!(wrong.recv_from(&mut data).await.unwrap(), (5, active));
            })
            .await
            .unwrap();
        }
    }
}
