//! Limits applied while reserving Pending snapshots.
use goat2_contracts::{PUBLISH_MAX_ACCOUNT_BYTES, PUBLISH_MAX_APPS, PUBLISH_MAX_SNAPSHOT_BYTES};

pub fn check_reservation(apps: u32, bytes: u64, snapshot_bytes: u64) -> Result<(), &'static str> {
    if snapshot_bytes > PUBLISH_MAX_SNAPSHOT_BYTES {
        return Err("snapshot_too_large");
    }
    if apps >= PUBLISH_MAX_APPS || bytes.saturating_add(snapshot_bytes) > PUBLISH_MAX_ACCOUNT_BYTES
    {
        return Err("quota_exceeded");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn limits_apply_at_the_exact_boundaries() {
        assert!(check_reservation(49, PUBLISH_MAX_ACCOUNT_BYTES - 1, 1).is_ok());
        assert_eq!(check_reservation(50, 0, 1), Err("quota_exceeded"));
        assert_eq!(
            check_reservation(0, PUBLISH_MAX_ACCOUNT_BYTES, 1),
            Err("quota_exceeded")
        );
        assert_eq!(
            check_reservation(0, 0, PUBLISH_MAX_SNAPSHOT_BYTES + 1),
            Err("snapshot_too_large")
        );
    }
}
