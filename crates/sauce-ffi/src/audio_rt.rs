//! No UniFFI conversions, ownership transfers, blocking lock acquisition, I/O
//! or allocation on the audio thread. Registry readers borrow the player for
//! the whole pull so its last reference can only be freed on the control side.
use crate::playback::Player;
use std::{
    collections::BTreeMap,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex, MutexGuard, RwLock,
    },
};

// Spread successive registrations across independent locks so teardown of a
// second core doesn't silence an unrelated player. No fixed handle limit.
type Registry = RwLock<BTreeMap<u64, Arc<Mutex<Player>>>>;
static PLAYERS: [Registry; 64] = [const { RwLock::new(BTreeMap::new()) }; 64];
static NEXT: AtomicU64 = AtomicU64::new(1);

fn registry(handle: u64) -> &'static Registry {
    &PLAYERS[handle as usize % PLAYERS.len()]
}

pub(crate) struct Registration {
    pub id: u64,
    player: Arc<Mutex<Player>>,
}

impl Registration {
    pub fn new() -> Self {
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        let player = Arc::new(Mutex::new(Player::default()));
        registry(id)
            .write()
            .unwrap_or_else(|e| e.into_inner())
            .insert(id, player.clone());
        Self { id, player }
    }

    pub fn control(&self) -> MutexGuard<'_, Player> {
        self.player.lock().unwrap_or_else(|e| e.into_inner())
    }
}

impl Drop for Registration {
    fn drop(&mut self) {
        registry(self.id)
            .write()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&self.id);
    }
}

fn try_player(handle: u64, f: impl FnOnce(&mut Player) -> u32) -> u32 {
    if handle == 0 || handle >= NEXT.load(Ordering::Relaxed) {
        return 0;
    }
    let Ok(registry) = registry(handle).try_read() else {
        return 0;
    };
    let Some(player) = registry.get(&handle) else {
        return 0;
    };
    let Ok(mut state) = player.try_lock() else {
        return 0;
    };
    f(&mut state)
}

/// Returns stereo frames rendered. All remaining output samples are silent.
///
/// # Safety
/// For a non-null, aligned pointer and a valid frame count, the caller must
/// provide exclusive writable storage for 2 * frame_count contiguous floats.
#[no_mangle]
pub unsafe extern "C" fn sauce_rt_render_interleaved(
    handle: u64,
    out_interleaved: *mut f32,
    frame_count: usize,
    output_sample_rate: u32,
) -> u32 {
    if out_interleaved.is_null()
        || !out_interleaved.is_aligned()
        || frame_count == 0
        || frame_count > u32::MAX as usize
        || frame_count > isize::MAX as usize / size_of::<[f32; 2]>()
    {
        return 0;
    }
    // C may pass uninitialized output. Initialize before forming a Rust slice.
    unsafe { out_interleaved.write_bytes(0, frame_count * 2) };
    try_player(handle, |player| {
        // SAFETY: the C contract guarantees capacity and exclusive access.
        let out = unsafe { std::slice::from_raw_parts_mut(out_interleaved, frame_count * 2) };
        player.render(out, output_sample_rate)
    })
}

#[no_mangle]
pub extern "C" fn sauce_rt_is_playing(handle: u64) -> u32 {
    try_player(handle, |player| u32::from(player.is_playing()))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn contended_control_returns_immediate_silence() {
        let registration = Registration::new();
        let _held = registration.control();
        let mut out = [1.; 32];
        assert_eq!(
            unsafe { sauce_rt_render_interleaved(registration.id, out.as_mut_ptr(), 16, 48000) },
            0
        );
        assert_eq!(out, [0.; 32]);
        assert_eq!(sauce_rt_is_playing(registration.id), 0);
    }
}
