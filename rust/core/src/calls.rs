//! Reconcile KDE Connect telephony events and Bluetooth phonebook snapshots.
use crate::protocol::flag;
use serde::{Deserialize, Serialize};
use serde_json::Value;

pub const LIMIT: usize = 200;

#[derive(Clone, Copy, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub enum Kind {
    Incoming,
    Outgoing,
    Answered,
    Missed,
    Connected,
}

impl Kind {
    pub fn label(self) -> &'static str {
        match self {
            Self::Incoming => "Incoming call",
            Self::Outgoing => "Outgoing call",
            Self::Answered => "Answered call",
            Self::Missed => "Missed call",
            Self::Connected => "Connected call",
        }
    }
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    pub id: String,
    pub date: f64,
    pub kind: Kind,
    pub number: Option<String>,
    pub name: Option<String>,
    pub from_phone: Option<bool>,
}

#[derive(Clone, Copy, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
enum Event {
    Ringing,
    Talking,
    MissedCall,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Pending {
    entry_id: String,
    event: Event,
    cancelled_at: Option<f64>,
}

#[derive(Default, Deserialize, Serialize)]
#[serde(default, rename_all = "camelCase")]
pub struct CallLog {
    pub entries: Vec<Entry>,
    pending: Option<Pending>,
    last_missed_packet: Option<i64>,
}

impl CallLog {
    pub fn with_entries(entries: Vec<Entry>) -> Self {
        Self {
            entries,
            ..Self::default()
        }
    }

    pub fn disconnect(&mut self) {
        self.pending = None;
        self.last_missed_packet = None;
    }

    pub fn record(&mut self, body: &Value, packet_id: i64, date: f64) {
        let Ok(event) = serde_json::from_value::<Event>(body["event"].clone()) else {
            return;
        };
        let number = body["phoneNumber"].as_str().filter(|s| !s.is_empty());
        let name = body["contactName"].as_str().filter(|s| !s.is_empty());
        let previous = self.pending.as_ref();
        let active = previous.and_then(|p| {
            self.entries
                .iter()
                .position(|call| call.id.eq_ignore_ascii_case(&p.entry_id))
        });
        let active_number = active.and_then(|i| self.entries[i].number.as_deref());
        let same_caller = number.is_none() || active_number.is_none() || number == active_number;
        if flag(&body["isCancel"]) {
            if same_caller && previous.is_some_and(|p| p.event == event) {
                if event == Event::Ringing {
                    // Some phones cancel a ring just before reporting its outcome.
                    self.pending.as_mut().unwrap().cancelled_at = Some(date);
                } else {
                    self.disconnect();
                }
            }
            return;
        }
        if event == Event::MissedCall && self.last_missed_packet == Some(packet_id) {
            return;
        }
        self.last_missed_packet = (event == Event::MissedCall).then_some(packet_id);
        let index = active.filter(|_| {
            same_caller
                && previous.is_some_and(|p| match p.event {
                    Event::Ringing => p
                        .cancelled_at
                        .is_none_or(|at| event != Event::Ringing && date - at <= 5.0),
                    Event::Talking => event == Event::Talking,
                    Event::MissedCall => false,
                })
        });
        let kind = match event {
            Event::Ringing => Kind::Incoming,
            Event::MissedCall => Kind::Missed,
            Event::Talking if index.is_some_and(|i| self.entries[i].kind != Kind::Connected) => {
                Kind::Answered
            }
            Event::Talking => Kind::Connected,
        };
        let entry_id = if let Some(i) = index {
            let item = &mut self.entries[i];
            item.kind = kind;
            if name.is_some() && (name != number || item.name.is_none()) {
                item.name = name.map(str::to_owned);
            }
            if number.is_some() {
                item.number = number.map(str::to_owned);
            }
            item.id.clone()
        } else {
            let id = uuid::Uuid::new_v4().to_string();
            self.entries.insert(
                0,
                Entry {
                    id: id.clone(),
                    date,
                    kind,
                    number: number.map(str::to_owned),
                    name: name.map(str::to_owned),
                    from_phone: None,
                },
            );
            self.entries.truncate(LIMIT);
            id
        };
        self.pending = (event != Event::MissedCall).then_some(Pending {
            entry_id,
            event,
            cancelled_at: None,
        });
    }

    pub fn merge(&mut self, mut snapshot: Vec<Entry>) {
        let mut previous = std::mem::take(&mut self.entries);
        for call in &mut snapshot {
            let exact = previous.iter().position(|p| {
                p.from_phone == Some(true)
                    && p.date == call.date
                    && p.number == call.number
                    && p.kind == call.kind
            });
            let index = exact.or_else(|| {
                previous
                    .iter()
                    .enumerate()
                    .filter(|(_, p)| {
                        if p.from_phone == Some(true) || (p.date - call.date).abs() > 5.0 {
                            return false;
                        }
                        let key = p.number.as_deref().and_then(number_key);
                        let same_number = p.number == call.number
                            || (key.is_some()
                                && key == call.number.as_deref().and_then(number_key));
                        same_number
                            && (p.kind == call.kind
                                || matches!(p.kind, Kind::Connected | Kind::Incoming)
                                || (p.kind == Kind::Answered && call.kind == Kind::Incoming))
                    })
                    .min_by(|(_, a), (_, b)| {
                        (a.date - call.date)
                            .abs()
                            .total_cmp(&(b.date - call.date).abs())
                    })
                    .map(|(i, _)| i)
            });
            if let Some(index) = index {
                let matched = previous.remove(index);
                call.id = matched.id;
                if call.name.is_none() {
                    call.name = matched.name;
                }
            }
        }
        snapshot.extend(previous.into_iter().filter(|p| p.from_phone != Some(true)));
        snapshot.sort_by(|a, b| b.date.total_cmp(&a.date));
        snapshot.truncate(LIMIT);
        self.entries = snapshot;
    }
}

pub fn number_key(number: &str) -> Option<String> {
    let digits: Vec<_> = number.chars().filter(|c| c.is_numeric()).collect();
    if digits.is_empty() || digits.len() * 2 < number.chars().filter(|c| !c.is_whitespace()).count()
    {
        return None;
    }
    Some(digits[digits.len().saturating_sub(10)..].iter().collect())
}

pub fn perform(data: &[u8], merge: bool) -> Option<Value> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Request {
        log: CallLog,
        body: Option<Value>,
        packet_id: Option<i64>,
        date: Option<f64>,
        snapshot: Option<Vec<Entry>>,
    }
    let mut request: Request = serde_json::from_slice(data).ok()?;
    if merge {
        request.log.merge(request.snapshot?);
    } else {
        request
            .log
            .record(request.body.as_ref()?, request.packet_id?, request.date?);
    }
    serde_json::to_value(request.log).ok()
}
