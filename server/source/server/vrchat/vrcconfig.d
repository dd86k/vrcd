/// VRChat API configuration
///
/// Copyright: dd86k <dd@dax.moe>
/// License: BSD-3-Clause-Clear
module server.vrchat.vrcconfig;

public import server.config : USER_AGENT;

/// Timeout for one VRChat API request. Holds the API mutex, so shorter than the ddcurl default.
enum long API_TIMEOUT_MS = 10_000;
