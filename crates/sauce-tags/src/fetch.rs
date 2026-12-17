//! Blocking provider calls for a library worker. No credentials or host runtime required.
use crate::{parse_lyrics, LyricsData, LyricsMode};
use regex::Regex;
use reqwest::{blocking::Client, redirect::Policy, StatusCode, Url};
use scraper::{Html, Node, Selector};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    io::Read,
    sync::{LazyLock, Mutex},
    time::{Duration, Instant},
};
use unicode_normalization::{char::is_combining_mark, UnicodeNormalization};

const SEARCH: &str = "https://lrclib.net/api/search";
const GET: &str = "https://lrclib.net/api/get";
const GENIUS: &str = "https://genius.com/api/search/multi";

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Provider {
    Lrclib,
    Genius,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct LyricsCandidate {
    pub title: String,
    pub artist: String,
    pub album: String,
    pub duration_secs: Option<f64>,
    pub duration_diff: Option<f64>,
    pub source: Provider,
    pub url: Option<String>,
    pub lyrics: LyricsData,
    pub swapped: bool,
}

#[derive(Debug, thiserror::Error)]
pub enum FetchError {
    #[error(transparent)]
    Request(#[from] reqwest::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Read(#[from] std::io::Error),
    #[error("Provider response is too large")]
    TooLarge,
}

type Result<T> = std::result::Result<T, FetchError>;

static FEATURE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)[(\[]\s*(?:feat\.?|ft\.?|featuring)\s+[^)\]]*[)\]]|(?:\s+|\s*[-–—]\s*)(?:feat\.?|ft\.?|featuring)\s+.*$").unwrap()
});
static SUFFIX: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)(?:[\s_\-–—]+(?:official|topic|music|vevo)|vevo)$").unwrap());
static SEGMENT: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"\([^()\[\]]*\)|\[[^()\[\]]*\]").unwrap());
static LABEL: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)^(?:leaks?|leaked|unreleased)\s*[-|:•–—]\s*|\s*[-|:•–—]\s*(?:leaks?|leaked|unreleased|official (?:music )?(?:video|audio)|lyrics?|visualizer)$|\s+(?-i:LEAK(?:ED|S)?|UNRELEASED)$").unwrap()
});
static NOISE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)^(?:(?:[\d,]+\s+)?Contributors\b.*|Translations?|Read More|You might also like|\d*Embed)$").unwrap()
});

fn compact(text: &str) -> String {
    text.nfkd()
        .filter(|&c| !is_combining_mark(c) && c.is_alphanumeric())
        .flat_map(char::to_lowercase)
        .collect()
}
fn spaces(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

pub fn clean_query_artist(artist: &str) -> String {
    let mut name = spaces(&FEATURE.replace_all(artist, " "));
    loop {
        let shorter = SUFFIX.replace(&name, "");
        if shorter.is_empty() || shorter == name {
            return name;
        }
        name = shorter.trim().to_owned();
    }
}

pub fn clean_query_title(title: &str) -> String {
    let mut name = spaces(&FEATURE.replace_all(title, " "));
    loop {
        let stripped = SEGMENT.replace_all(&name, " ");
        let shorter = spaces(
            &LABEL.replace_all(
                stripped
                    .trim()
                    .trim_matches(['-', '–', '—', '|', '•'])
                    .trim(),
                "",
            ),
        );
        if shorter.is_empty() || shorter == name {
            return name;
        }
        name = shorter;
    }
}

fn title_rank(title: &str, expected: &str) -> Option<u8> {
    let title = clean_query_title(title);
    let (a, b) = (compact(&title), compact(expected));
    if a.is_empty() || b.is_empty() {
        return None;
    }
    if a == b {
        return Some(0);
    }
    (title.split('/').any(|t| compact(t) == b) || expected.split('/').any(|t| compact(t) == a))
        .then_some(1)
}

struct Query {
    title: String,
    artist: String,
    duration: Option<f64>,
    swapped: bool,
}
impl Query {
    fn new(title: &str, artist: &str, duration: Option<f64>, swapped: bool) -> Self {
        let mut artist = clean_query_artist(artist);
        if matches!(
            compact(&artist).as_str(),
            "unknown" | "unknownartist" | "me"
        ) {
            artist.clear();
        }
        Self {
            title: clean_query_title(title),
            artist,
            duration: duration.filter(|s| s.is_finite() && *s > 0.),
            swapped,
        }
    }
    fn matches(&self, title: &str, artist: &str) -> bool {
        title_rank(title, &self.title).is_some()
            && (self.artist.is_empty()
                || compact(&clean_query_artist(artist)) == compact(&self.artist))
    }
    fn difference(&self, duration: Option<f64>) -> Option<f64> {
        self.duration.zip(duration).map(|(a, b)| (a - b).abs())
    }
    fn parts(&self) -> impl Iterator<Item = &str> {
        std::iter::once(self.title.as_str()).chain(
            self.title
                .split('/')
                .map(str::trim)
                .filter(|s| !s.is_empty() && *s != self.title)
                .take(4),
        )
    }
}

fn text<'a>(record: &'a Value, name: &str) -> &'a str {
    record[name].as_str().unwrap_or_default().trim()
}
fn seconds(r: &Value) -> Option<f64> {
    r["duration_seconds"]
        .as_f64()
        .or_else(|| r["duration"].as_f64())
        .filter(|&s| s > 0.)
}

fn lrclib_matches(records: &Value, query: &Query) -> Vec<LyricsCandidate> {
    let records = records
        .as_array()
        .map_or_else(|| std::slice::from_ref(records), Vec::as_slice);
    records
        .iter()
        .filter_map(|r| {
            let (title, artist) = (text(r, "trackName"), text(r, "artistName"));
            if r["instrumental"] == true || !query.matches(title, artist) {
                return None;
            }
            let mut lyrics = parse_lyrics(text(r, "syncedLyrics"));
            if lyrics.mode != LyricsMode::Synced {
                lyrics = parse_lyrics(text(r, "plainLyrics"));
            }
            if lyrics.mode == LyricsMode::None {
                return None;
            }
            let duration_secs = seconds(r);
            Some(LyricsCandidate {
                title: title.into(),
                artist: artist.into(),
                album: text(r, "albumName").into(),
                duration_secs,
                duration_diff: query.difference(duration_secs),
                source: Provider::Lrclib,
                url: r["id"].as_u64().map(|id| format!("{GET}/{id}")),
                lyrics,
                swapped: query.swapped,
            })
        })
        .collect()
}

fn rank(candidates: &mut Vec<LyricsCandidate>, query: &Query) {
    candidates.sort_by_cached_key(|c| {
        let diff = c.duration_diff.unwrap_or(f64::INFINITY);
        (
            c.lyrics.mode != LyricsMode::Synced,
            diff > 2.,
            title_rank(&c.title, &query.title),
            diff.to_bits(),
        )
    });
    let mut seen = std::collections::HashSet::new();
    candidates.retain(|c| {
        seen.insert((
            c.title.clone(),
            c.artist.clone(),
            c.album.clone(),
            c.duration_secs.map(f64::to_bits),
            c.lyrics.raw_text.clone(),
        ))
    });
}

fn song_page(path: &str) -> Option<String> {
    let url = Url::parse("https://genius.com/").ok()?.join(path).ok()?;
    (url.scheme() == "https"
        && matches!(url.host_str(), Some("genius.com" | "www.genius.com"))
        && url.username().is_empty()
        && url.password().is_none()
        && url.port().is_none()
        && url.path() != "/")
        .then(|| url.to_string())
}

fn genius_matches(json: &Value, query: &Query) -> Vec<LyricsCandidate> {
    let response = &json["response"];
    let groups =
        std::iter::once(response).chain(response["sections"].as_array().into_iter().flatten());
    let mut candidates = Vec::new();
    for hit in groups.flat_map(|g| g["hits"].as_array().into_iter().flatten()) {
        if hit["type"].as_str().is_some_and(|kind| kind != "song") {
            continue;
        }
        let r = &hit["result"];
        let title = text(r, "title");
        let artist = text(&r["primary_artist"], "name");
        if artist.is_empty() || !query.matches(title, artist) {
            continue;
        }
        let mut path = text(r, "url");
        if path.is_empty() {
            path = text(r, "path");
        }
        let Some(url) = song_page(path) else {
            continue;
        };
        let duration_secs = seconds(r);
        candidates.push(LyricsCandidate {
            title: title.into(),
            artist: artist.into(),
            album: text(&r["album"], "name").into(),
            duration_secs,
            duration_diff: query.difference(duration_secs),
            source: Provider::Genius,
            url: Some(url),
            lyrics: LyricsData::default(),
            swapped: query.swapped,
        });
    }
    rank(&mut candidates, query);
    if query.artist.is_empty()
        && candidates
            .iter()
            .map(|c| compact(&c.artist))
            .collect::<std::collections::HashSet<_>>()
            .len()
            > 1
    {
        return Vec::new();
    }
    candidates
}

fn genius_lyrics(html: &str) -> LyricsData {
    let document = Html::parse_document(html);
    let selector = Selector::parse(r#"div[data-lyrics-container="true"]"#).unwrap();
    let mut out = String::new();
    for container in document.select(&selector) {
        for node in container.descendants() {
            if node
                .ancestors()
                .take_while(|p| p.id() != container.id())
                .filter_map(|p| p.value().as_element())
                .any(|el| {
                    matches!(el.name(), "script" | "style" | "button")
                        || el.attr("data-exclude-from-selection") == Some("true")
                        || [
                            "LyricsHeader",
                            "BeforeLyrics",
                            "Contributors",
                            "Translation",
                        ]
                        .iter()
                        .any(|key| el.attr("class").unwrap_or("").contains(key))
                })
            {
                continue;
            }
            match node.value() {
                Node::Text(s) => out.push_str(s),
                Node::Element(el) if el.name() == "br" => out.push('\n'),
                _ => (),
            }
        }
        out.push('\n');
    }
    parse_lyrics(
        &out.lines()
            .map(str::trim)
            .filter(|l| !NOISE.is_match(l))
            .collect::<Vec<_>>()
            .join("\n"),
    )
}

fn lookup(
    title: &str,
    artist: &str,
    duration: Option<f64>,
    mut request: impl FnMut(&str, &[(&str, &str)]) -> Result<String>,
) -> Result<Vec<LyricsCandidate>> {
    let mut error = None;
    let original = Query::new(title, artist, duration, false);
    if compact(&original.title).is_empty() {
        return Ok(Vec::new());
    }
    let try_swap =
        !original.artist.is_empty() && compact(&original.title) != compact(&original.artist);
    for query in [original, Query::new(artist, title, duration, true)] {
        if query.swapped && (!try_swap || query.artist.is_empty()) {
            break;
        }
        let mut candidates = Vec::new();
        for part in query.parts() {
            let fields = [("track_name", part), ("artist_name", query.artist.as_str())];
            let mut fetch = |url: &str, params: &[(&str, &str)]| match request(url, params)
                .and_then(|raw| Ok(serde_json::from_str::<Value>(&raw)?))
            {
                Ok(json) => candidates.extend(lrclib_matches(&json, &query)),
                Err(e) => error = Some(e),
            };
            if !query.artist.is_empty() {
                let mut params = fields.to_vec();
                let duration = query.duration.map(|s| s.round().to_string());
                if let Some(ref s) = duration {
                    params.push(("duration", s));
                }
                fetch(GET, &params);
                fetch(SEARCH, &fields);
            } else {
                fetch(SEARCH, &[("q", part)]);
            }
        }
        if candidates.is_empty() && !query.artist.is_empty() {
            match request(SEARCH, &[("q", &query.title)])
                .and_then(|raw| Ok(serde_json::from_str::<Value>(&raw)?))
            {
                Ok(json) => candidates.extend(lrclib_matches(&json, &query)),
                Err(e) => error = Some(e),
            }
        }
        if !candidates.is_empty() {
            rank(&mut candidates, &query);
            return Ok(candidates);
        }
        for part in query.parts() {
            let q = format!("{} {part}", query.artist);
            let hits = match request(GENIUS, &[("q", q.trim())])
                .and_then(|raw| Ok(serde_json::from_str::<Value>(&raw)?))
            {
                Ok(json) => genius_matches(&json, &query),
                Err(e) => {
                    error = Some(e);
                    continue;
                }
            };
            for mut hit in hits.into_iter().take(3) {
                match request(hit.url.as_deref().unwrap(), &[]) {
                    Ok(html) => {
                        hit.lyrics = genius_lyrics(&html);
                        if hit.lyrics.mode != LyricsMode::None {
                            return Ok(vec![hit]);
                        }
                    }
                    Err(e) => error = Some(e),
                }
            }
        }
    }
    if let Some(err) = error {
        return Err(err);
    }
    Ok(Vec::new())
}

fn pace(url: &str) {
    static LRC_NEXT: Mutex<Option<Instant>> = Mutex::new(None);
    static GENIUS_NEXT: Mutex<Option<Instant>> = Mutex::new(None);
    let clock = if url == GET || url == SEARCH {
        &LRC_NEXT
    } else {
        &GENIUS_NEXT
    };
    let mut next = clock.lock().unwrap_or_else(|e| e.into_inner());
    let now = Instant::now();
    let start = next.unwrap_or(now).max(now);
    *next = Some(start + Duration::from_millis(300));
    drop(next);
    std::thread::sleep(start - now);
}

/// Search LRCLIB versions, then try verified Genius song pages and reversed credits.
pub fn search_lyrics_candidates(
    title: &str,
    artist: &str,
    duration_secs: Option<f64>,
) -> Result<Vec<LyricsCandidate>> {
    let client = Client::builder()
        .user_agent(concat!("sauce-core/", env!("CARGO_PKG_VERSION")))
        .timeout(Duration::from_secs(10))
        .redirect(Policy::none())
        .build()?;
    lookup(title, artist, duration_secs, |url, params| {
        pace(url);
        let response = client.get(url).query(params).send()?;
        if response.status() == StatusCode::NOT_FOUND {
            return Ok("[]".into());
        }
        const LIMIT: u64 = 8 * 1024 * 1024;
        let mut raw = String::new();
        response
            .error_for_status()?
            .take(LIMIT + 1)
            .read_to_string(&mut raw)?;
        if raw.len() as u64 > LIMIT {
            return Err(FetchError::TooLarge);
        }
        Ok(raw)
    })
}

pub fn fetch_lyrics(
    title: &str,
    artist: &str,
    duration_secs: Option<f64>,
) -> Result<Option<LyricsData>> {
    Ok(search_lyrics_candidates(title, artist, duration_secs)?
        .into_iter()
        .next()
        .map(|c| c.lyrics))
}

#[cfg(test)]
mod tests;
