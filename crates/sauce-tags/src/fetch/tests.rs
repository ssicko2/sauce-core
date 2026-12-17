use super::*;
use serde_json::json;

const SEARCH_RESPONSE: &str = r#"[
 {"id":1,"trackName":"Paper","artistName":"Zoe","duration":180,"plainLyrics":"plain"},
 {"id":2,"trackName":"Paper","artistName":"Zoë","duration":183,"syncedLyrics":"[00:02.30]Longer"},
 {"id":3,"trackName":"Paper","artistName":"Zoe","duration":180.5,"syncedLyrics":"[00:01.00]Best","plainLyrics":"Best"},
 {"trackName":"Paper","artistName":"Zoe","duration":180,"syncedLyrics":"[00:00.01]Ignored","instrumental":true},
 {"trackName":"Paper","artistName":"Different","duration":180,"syncedLyrics":"[00:00.01]Ignored"},
 {"trackName":"Cloud","artistName":"Zoe","duration":180,"plainLyrics":"Ignored"},
 {"trackName":"Paper","artistName":"Zoe","syncedLyrics":"not timed","plainLyrics":"Fallback"}
]"#;

const HITS: &str = r#"{"response":{"sections":[{"hits":[
 {"type":"artist","result":{"title":"Sky","primary_artist":{"name":"Ana"},"url":"https://genius.com/wrong"}},
 {"type":"song","result":{"title":"Sky","primary_artist":{"name":"Ana"},"url":"https://fake.example/bad"}},
 {"type":"song","result":{"title":"Sky","primary_artist":{"name":"Ana"},"duration":201,"path":"/Ana-sky-lyrics"}},
 {"type":"song","result":{"title":"Sky","primary_artist":{"name":"Ana"},"duration_seconds":238,"path":"/long-lyrics"}}
]}]}}"#;

const PAGE: &str = r#"<div>Header</div><div data-lyrics-container="true"><div class="LyricsHeader">Skip</div>3 Contributors<br/>[Verse]<br/><a>Red</a> &amp; blue<br/><button>Read</button><span data-exclude-from-selection="true">Noise</span>Take <b>two</b><script>noise</script></div><div data-lyrics-container="true">Last<br>123Embed</div>"#;

#[test]
fn cleans_upload_noise_and_preserves_credit_matching() {
    assert_eq!(
        clean_query_title("Paper (feat. Guest) [HD] (Official Music Video)"),
        "Paper"
    );
    assert_eq!(clean_query_artist("ZoëVEVO - Topic feat. Guest"), "Zoë");
    assert_eq!(clean_query_title("UNRELEASED - Home (v2 [demo])"), "Home");
    assert_eq!(title_rank("One / Two", "two"), Some(1));
    assert_eq!(title_rank("Two Steps", "two"), None);
    assert_eq!(title_rank("L'Èté", "l ete"), Some(0));
}

#[test]
fn lrclib_get_and_search_rank_and_deduplicate() {
    let mut urls = Vec::new();
    let result = lookup(
        "Paper (Lyrics)",
        "Zoë - Topic",
        Some(180.),
        |url, params| {
            urls.push(url.to_owned());
            assert!(params.contains(&("track_name", "Paper")));
            match url {
                GET => {
                    assert!(params.contains(&("duration", "180")));
                    Ok(serde_json::from_str::<Value>(SEARCH_RESPONSE).unwrap()[2].to_string())
                }
                SEARCH => Ok(SEARCH_RESPONSE.into()),
                _ => panic!("unexpected provider"),
            }
        },
    )
    .unwrap();
    assert_eq!(urls, [GET, SEARCH]);
    assert_eq!(result.len(), 4);
    assert_eq!(result[0].duration_diff, Some(0.5));
    assert_eq!(result[0].lyrics.lines[0].text, "Best");
    assert_eq!(result[1].lyrics.mode, LyricsMode::Synced);
    assert_eq!(result[2].lyrics.raw_text, "plain");
    assert_eq!(result[3].lyrics.raw_text, "Fallback");
}

#[test]
fn genius_swap_and_retry_uses_verified_page_only() {
    let mut searches = Vec::new();
    let result = lookup("Ana", "Sky", Some(200.), |url, params| match url {
        SEARCH | GET => Ok("[]".into()),
        GENIUS => {
            searches.push(params[0].1.to_string());
            Ok(HITS.into())
        }
        "https://genius.com/Ana-sky-lyrics" => Ok(PAGE.into()),
        _ => panic!("unexpected page {url}"),
    })
    .unwrap();
    assert_eq!(searches, ["Sky Ana", "Ana Sky"]);
    assert_eq!(result[0].source, Provider::Genius);
    assert!(result[0].swapped);
    assert_eq!(
        result[0].lyrics.raw_text,
        "[Verse]\nRed & blue\nTake two\nLast"
    );
}

#[test]
fn top_level_genius_hits_and_ambiguous_names() {
    let json = json!({"response":{"hits":[
        {"result":{"title":"Hit","primary_artist":{"name":"A"},"path":"/a"}},
        {"result":{"title":"Hit","primary_artist":{"name":"B"},"path":"/b"}}
    ]}});
    assert!(genius_matches(&json, &Query::new("Hit", "", None, false)).is_empty());
    assert_eq!(
        genius_matches(&json, &Query::new("Hit", "A", None, false)).len(),
        1
    );
    assert!(song_page("//other.example/hi").is_none());
    assert!(song_page("http://genius.com/wrong").is_none());
}

#[test]
fn provider_failure_still_allows_fallback() {
    let result = lookup("Sky", "Ana", Some(201.), |url, _| match url {
        GET | SEARCH => Ok("malformed".into()),
        GENIUS => Ok(HITS.into()),
        _ => Ok(PAGE.into()),
    })
    .unwrap();
    assert_eq!(result[0].source, Provider::Genius);
    assert!(!result[0].swapped);
    assert!(
        lookup("Song", "Unknown Artist", None, |_, _| Ok("[]".into()))
            .unwrap()
            .is_empty()
    );
}
