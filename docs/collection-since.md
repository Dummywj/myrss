# Collection publication boundary

`feeds.collect_since` is an optional timezone-aware publication cutoff, added by migration `aa9b01c24f71`. A null value preserves existing collection behavior. Set explicit feed IDs to the user's approved timestamp; do not apply a blanket update to existing subscriptions.

RSS and RSSHub feeds with a configured cutoff also reject older and undated items. Their incremental boundary is the later of the configured cutoff and the latest valid stored publication date, captured before processing a batch. RSS feeds without a configured cutoff retain their existing ability to import older and undated entries. Setting the field does not start collection or create tasks.
