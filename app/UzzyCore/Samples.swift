import Foundation

// Fictional data for the tests and the debug scenarios; never in a Release build.
#if DEBUG

/// Sanitized sample responses, in the formats observed while validating the
/// sources. They contain no real personal data.
public enum Samples {
    /// A fictional session of the sample account.
    public static let session = Session(accessToken: "sample-token", accountID: "sample-account")

    /// The sample session as Claude Code keeps it, on the Max plan.
    public static let claudeSession = Session(accessToken: "sample-token", accountID: "sample-account", plan: "max")

    /// The sample session as Cursor keeps it, on the Pro+ plan.
    public static let cursorSession = Session(accessToken: "sample-token", accountID: "sample-account", plan: "pro_plus")

    /// Reading moment consistent with the sample responses: 2026-09-23T14:32:00Z.
    public static let readingMoment = Date(timeIntervalSince1970: 1_790_173_920)

    /// The `rate_limits` of Claude Code's `get_usage` control response, with
    /// its `subscription_type`, on the Max plan. `limits[]` repeats both
    /// windows, as the real response does. Includes fields that are ignored
    /// (opaque names and empty per-model limits) and a disabled
    /// `extra_usage`, which shows no usage credits.
    public static let claudeUsageResponse = Data(#"""
    {
      "subscription_type": "max",
      "five_hour": {"utilization": 35.0, "resets_at": "2026-09-23T17:00:00.000000+00:00"},
      "seven_day": {"utilization": 62.0, "resets_at": "2026-09-25T09:00:00.000000+00:00"},
      "seven_day_oauth_apps": null,
      "seven_day_opus": null,
      "seven_day_sonnet": null,
      "iguana_necktie": null,
      "extra_usage": {"is_enabled": false, "monthly_limit": null, "used_credits": null, "utilization": null},
      "limits": [
        {"kind": "session", "percent": 35.0, "resets_at": "2026-09-23T17:00:00.000000+00:00", "scope": null},
        {"kind": "weekly_all", "percent": 62.0, "resets_at": "2026-09-25T09:00:00.000000+00:00", "scope": null}
      ]
    }
    """#.utf8)

    /// Codex's `account/rateLimits/read` result from `codex app-server`, on
    /// the Plus plan. The main limit (`codex`) is repeated under
    /// `rateLimitsByLimitId`, as the app server sends it. Includes fields
    /// that are ignored (identifiers, spend control and the upsell).
    public static let codexUsageResponse = Data(#"""
    {
      "ordinaryUsageAllowed": true,
      "rateLimits": {
        "limitId": "codex",
        "limitName": null,
        "normalModelSlug": null,
        "primary": {"usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1790186400},
        "secondary": {"usedPercent": 41, "windowDurationMins": 10080, "resetsAt": 1790575200},
        "credits": {"hasCredits": true, "unlimited": false, "balance": "0"},
        "individualLimit": null,
        "spendControlReached": false,
        "planType": "plus",
        "rateLimitReachedType": null
      },
      "rateLimitsByLimitId": {
        "codex": {
          "limitId": "codex",
          "limitName": null,
          "primary": {"usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1790186400},
          "secondary": {"usedPercent": 41, "windowDurationMins": 10080, "resetsAt": 1790575200},
          "credits": {"hasCredits": true, "unlimited": false, "balance": "0"},
          "planType": "plus"
        }
      },
      "rateLimitResetCredits": {"availableCount": 0, "credits": []},
      "accountId": "sample-account",
      "rateLimitUpsell": null
    }
    """#.utf8)

    public static let cursorPlanResponse = Data(#"{"planInfo":{"includedUsagePeriod":"INCLUDED_USAGE_PERIOD_MONTHLY"}}"#.utf8)

    /// Cursor's `POST /aiserver.v1.DashboardService/GetCurrentPeriodUsage`.
    /// The billing cycle runs from 2026-09-10 to 2026-10-10 (UTC). Includes
    /// fields ignored for legacy plans: `totalPercentUsed`, which contradicts
    /// the separate bags, the amounts in cents and the text messages.
    public static let cursorUsageResponse = Data(#"""
    {
      "billingCycleStart": "1788998400000",
      "billingCycleEnd": "1791590400000",
      "planUsage": {
        "totalSpend": 2800,
        "includedSpend": 2800,
        "remaining": 17200,
        "limit": 20000,
        "remainingBonus": false,
        "bonusTooltip": "Sample bonus text",
        "autoPercentUsed": 18.5,
        "apiPercentUsed": 42.75,
        "totalPercentUsed": 3.1
      },
      "spendLimitUsage": {"limitType": "user"},
      "displayThreshold": 50,
      "enabled": true,
      "displayMessage": "You've used 14% of your included usage",
      "autoModelSelectedDisplayMessage": "Sample message",
      "namedModelSelectedDisplayMessage": "Sample message",
      "autoBucketModels": ["sample-model"]
    }
    """#.utf8)

    /// `agy -p "/usage" --output-format json`, read at 2026-09-23T14:32:00Z.
    /// Each group sends its weekly bucket before its 5-hour one. Gemini is
    /// in use; nobody used Claude and GPT yet, so its buckets are full and
    /// reset at the Unix epoch. Includes fields that are ignored (the text
    /// `response`, descriptions and token usage).
    public static let antigravityUsageResponse = Data(#"""
    {
      "conversation_id": "",
      "status": "SUCCESS",
      "response": "Gemini Models\tWeekly Limit Remaining\t64%\t2026-09-28T12:32:00Z\n",
      "duration_seconds": 0,
      "num_turns": 0,
      "usage": {"input_tokens": 0, "output_tokens": 0, "thinking_tokens": 0, "cache_read_tokens": 0, "total_tokens": 0},
      "command": {
        "name": "usage",
        "data": {
          "description": "Sample description",
          "groups": [
            {
              "name": "Gemini Models",
              "description": "Models within this group: Gemini Flash, Gemini Pro",
              "buckets": [
                {"id": "gemini-weekly", "name": "Weekly Limit Remaining", "description": "Sample description",
                 "window": "weekly", "remaining_fraction": 0.64, "reset_time": "2026-09-28T12:32:00Z"},
                {"id": "gemini-5h", "name": "Five Hour Limit Remaining", "description": "Sample description",
                 "window": "5h", "remaining_fraction": 0.96, "reset_time": "2026-09-23T18:17:00Z"}
              ]
            },
            {
              "name": "Claude and GPT models",
              "description": "Models within this group: Claude Opus, Claude Sonnet",
              "buckets": [
                {"id": "3p-weekly", "name": "Weekly Limit Remaining", "window": "weekly",
                 "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"},
                {"id": "3p-5h", "name": "Five Hour Limit Remaining", "window": "5h",
                 "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"}
              ]
            }
          ]
        }
      }
    }
    """#.utf8)
}

#endif
