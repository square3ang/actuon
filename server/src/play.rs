use crate::rooms::{self, Report, RoomError, Rooms};
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
#[cfg(test)]
use serde_json::Value;
use std::sync::Mutex;
use std::time::{Duration, Instant};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio_tungstenite::tungstenite::protocol::{Role, WebSocketConfig};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::WebSocketStream;

/// A player's own limit, so one connection cannot make the server work flat out.
const MIN_GAP: Duration = Duration::from_millis(40);
/// Clients report every 100 ms; silence this long drops half-open or parked sockets.
const IDLE_TIMEOUT: Duration = Duration::from_secs(60);
/// Far above any command: a title is the longest field.
const MAX_MESSAGE: usize = 4096;
const MAX_TITLE: usize = 256;

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Command {
    Create {
        sha256: String,
        title: String,
    },
    Join {
        code: String,
    },
    Chart {
        sha256: String,
        title: String,
    },
    Start,
    Report {
        round: u32,
        has_chart: bool,
        ex: u32,
        judged: u32,
        gauge: f32,
        done: bool,
    },
}

pub struct Session {
    user: i64,
    name: String,
    code: Option<String>,
}

fn random_bytes<const N: usize>() -> Result<[u8; N], RoomError> {
    let mut raw = [0u8; N];
    getrandom::getrandom(&mut raw).map_err(|_| RoomError::TooMany)?;
    Ok(raw)
}

fn check_chart(sha256: &str, title: &str) -> Result<(), RoomError> {
    if crate::valid_sha(sha256) && title.chars().count() <= MAX_TITLE {
        Ok(())
    } else {
        Err(RoomError::BadRequest)
    }
}

impl Session {
    pub fn new(user: i64, name: String) -> Session {
        Session {
            user,
            name,
            code: None,
        }
    }

    #[cfg(test)]
    pub fn handle(&mut self, rooms: &Mutex<Rooms>, text: &str, now: Instant) -> Value {
        serde_json::from_str(&self.handle_json(rooms, text, now)).expect("valid json")
    }

    pub fn handle_json(&mut self, rooms: &Mutex<Rooms>, text: &str, now: Instant) -> String {
        self.apply(rooms, text, now).unwrap_or_else(|e| {
            let (status, error) = e.status();
            format!(r#"{{"type":"error","status":{status},"error":"{error}"}}"#)
        })
    }

    fn apply(
        &mut self,
        rooms: &Mutex<Rooms>,
        text: &str,
        now: Instant,
    ) -> Result<String, RoomError> {
        let command: Command = serde_json::from_str(text).map_err(|_| RoomError::BadRequest)?;
        let mut rooms = rooms.lock().unwrap_or_else(|e| e.into_inner());
        let user = self.user;
        match command {
            Command::Create { sha256, title } => {
                if !(sha256.is_empty() && title.is_empty()) {
                    check_chart(&sha256, &title)?;
                }
                let code = rooms::code_from(&random_bytes()?);
                rooms.create(code.clone(), user, &self.name, &sha256, &title, now)?;
                self.code = Some(code);
            }
            Command::Join { code } => {
                if !rooms::valid_code(&code) {
                    return Err(RoomError::NotFound);
                }
                rooms.join(&code, user, &self.name, now)?;
                self.code = Some(code);
            }
            Command::Chart { sha256, title } => {
                check_chart(&sha256, &title)?;
                rooms.set_chart(self.room()?, user, &sha256, &title, now)?;
            }
            // The seed goes out as a decimal string: JSON numbers lose the top bits.
            Command::Start => {
                rooms.start(self.room()?, user, u64::from_le_bytes(random_bytes()?), now)?
            }
            Command::Report {
                round,
                has_chart,
                ex,
                judged,
                gauge,
                done,
            } => {
                let report = Report {
                    round,
                    has_chart,
                    ex,
                    judged,
                    gauge,
                    done,
                };
                return rooms.report_json(self.room()?, user, &report, now);
            }
        }
        rooms.view_of_json(self.room()?, user, now)
    }

    fn room(&self) -> Result<&str, RoomError> {
        self.code.as_deref().ok_or(RoomError::NotFound)
    }
}

pub async fn serve<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    rooms: &Mutex<Rooms>,
    session: Session,
) {
    serve_with_timeout(stream, rooms, session, IDLE_TIMEOUT).await;
}

async fn serve_with_timeout<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    rooms: &Mutex<Rooms>,
    mut session: Session,
    idle_timeout: Duration,
) {
    let config = WebSocketConfig::default()
        .max_message_size(Some(MAX_MESSAGE))
        .max_frame_size(Some(MAX_MESSAGE));
    let mut ws = WebSocketStream::from_raw_socket(stream, Role::Server, Some(config)).await;
    let mut last = Instant::now();
    loop {
        let msg = match tokio::time::timeout(idle_timeout, ws.next()).await {
            Ok(Some(Ok(msg))) => msg,
            _ => break,
        };
        tokio::time::sleep(MIN_GAP.saturating_sub(last.elapsed())).await;
        last = Instant::now();
        let text = match msg {
            Message::Text(text) => text,
            // tungstenite answers a ping itself, on the next read or send.
            Message::Ping(_) | Message::Pong(_) => continue,
            _ => break,
        };
        let answer = session.handle_json(rooms, text.as_str(), last);
        if ws.send(Message::text(answer)).await.is_err() {
            break;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SHA: &str = "0000000000000000000000000000000000000000000000000000000000000000";

    #[test]
    fn a_session_runs_a_room() {
        let rooms = Mutex::new(Rooms::default());
        let now = Instant::now();
        let mut host = Session::new(1, "one".into());
        let mut guest = Session::new(2, "two".into());
        assert_eq!(
            host.handle(&rooms, "{\"type\":\"start\"}", now)["status"],
            404,
            "no room yet"
        );
        assert_eq!(host.handle(&rooms, "not json", now)["status"], 400);
        let bad = format!("{{\"type\":\"create\",\"sha256\":\"../x\",\"title\":\"t\"}}");
        assert_eq!(
            host.handle(&rooms, &bad, now)["status"],
            400,
            "a chart hash is checked"
        );
        let bare = "{\"type\":\"create\",\"sha256\":\"\",\"title\":\"\"}";
        assert_eq!(
            host.handle(&rooms, bare, now)["type"],
            "room",
            "a room opens with no chart"
        );
        assert_eq!(
            host.handle(&rooms, "{\"type\":\"start\"}", now)["status"],
            400,
            "nothing to start without a chart"
        );
        let untitled = format!("{{\"type\":\"create\",\"sha256\":\"\",\"title\":\"t\"}}");
        assert_eq!(
            host.handle(&rooms, &untitled, now)["status"],
            400,
            "a title needs its chart"
        );
        let made = host.handle(
            &rooms,
            &format!("{{\"type\":\"create\",\"sha256\":\"{SHA}\",\"title\":\"t\"}}"),
            now,
        );
        assert_eq!(made["type"], "room");
        let code = made["code"].as_str().unwrap().to_string();
        assert_eq!(
            guest.handle(&rooms, "{\"type\":\"join\",\"code\":\"a/b\"}", now)["status"],
            404
        );
        let joined = guest.handle(
            &rooms,
            &format!("{{\"type\":\"join\",\"code\":\"{code}\"}}"),
            now,
        );
        assert_eq!(joined["players"].as_array().unwrap().len(), 2);
        assert_eq!(
            guest.handle(&rooms, "{\"type\":\"start\"}", now)["status"],
            403,
            "only the host starts"
        );
        assert_eq!(host.handle(&rooms, "{\"type\":\"start\"}", now)["round"], 1);
        let report = "{\"type\":\"report\",\"round\":1,\"has_chart\":true,\"ex\":7,\"judged\":4,\"gauge\":50,\"done\":false}";
        assert_eq!(guest.handle(&rooms, report, now)["players"][1]["ex"], 7);
        rooms.lock().unwrap().leave(2);
        let seen = host.handle(&rooms, report, now);
        assert_eq!(
            seen["players"].as_array().unwrap().len(),
            1,
            "a player who left is gone"
        );
    }

    #[test]
    fn idle_socket_times_out_and_pings_are_throttled() {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();

            // Silent client must be dropped once idle_timeout expires.
            let _silent = tokio::net::TcpStream::connect(addr).await.unwrap();
            let (server, _) = listener.accept().await.unwrap();
            let rooms = Mutex::new(Rooms::default());
            let started = Instant::now();
            serve_with_timeout(
                server,
                &rooms,
                Session::new(1, "idle".into()),
                Duration::from_millis(50),
            )
            .await;
            assert!(
                started.elapsed() < Duration::from_secs(1),
                "idle socket should close promptly"
            );

            // Repeated pings are throttled by MIN_GAP before a following command replies.
            let client = tokio::net::TcpStream::connect(addr).await.unwrap();
            let (server, _) = listener.accept().await.unwrap();
            let rooms = std::sync::Arc::new(Mutex::new(Rooms::default()));
            let rooms_bg = rooms.clone();
            let task = tokio::spawn(async move {
                serve_with_timeout(
                    server,
                    &rooms_bg,
                    Session::new(2, "pinger".into()),
                    Duration::from_secs(2),
                )
                .await;
            });
            let mut ws = WebSocketStream::from_raw_socket(client, Role::Client, None).await;
            let ping_start = Instant::now();
            for _ in 0..3 {
                ws.send(Message::Ping(vec![1].into())).await.unwrap();
            }
            ws.send(Message::text(
                "{\"type\":\"create\",\"sha256\":\"\",\"title\":\"\"}",
            ))
            .await
            .unwrap();
            loop {
                match ws.next().await.unwrap().unwrap() {
                    Message::Pong(_) => continue,
                    Message::Text(t) => {
                        assert!(t.contains("\"type\":\"room\""), "got {t}");
                        break;
                    }
                    other => panic!("unexpected frame: {other:?}"),
                }
            }
            assert!(
                ping_start.elapsed() >= MIN_GAP * 3,
                "pings must not bypass MIN_GAP ({:?})",
                ping_start.elapsed()
            );
            drop(ws);
            let _ = task.await;
        });
    }
}
