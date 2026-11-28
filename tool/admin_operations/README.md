# PageClock account administration

Existing server-allowlisted administrators are owners. An owner grants and revokes sub-admin access from a client's profile. Sub-admins can inspect analytics, block ordinary clients and compose notifications. Blocking removes delegated access, sets the Auth sign-in ban and restricts cloud session and inbox access for existing tokens. Unblocking restores the previous ban setting if the PageClock ban is still present. It leaves the account at client level. Offline reading remains available.

Clients receive plain-text messages in Home and Settings → Notifications. A broadcast is one stored message visible to clients who had signed up by the send time. The inbox refreshes every 30 seconds while observed and displays the latest 100. Delivery to a closed app through APNs or FCM is outside this implementation.

## Deployment sequence

1. Apply migration 0004 to the existing PageClock Supabase project. Existing accounts in the admin allowlist retain ownership. No change to the existing admin-analytics Edge Function is needed.
2. Verify the owner can open a client profile and see its server-reported role. Use dedicated test accounts for the following acceptance checks.
3. Merge the Flutter UI after CI, verify the Pages deployment, then tag the validated main commit for the signed Android release.

## Project test plan

| Area | Test | Expected result |
|---|---|---|
| Delegation | Grant, revoke and reuse an existing session | Permission changes apply on the next server operation |
| Role boundaries | Delegate as sub-admin, block owner, send as ordinary client | Server rejects each operation |
| Blocking | Block, try cloud write and inbox read, unblock | Write denied and messages hidden while blocked; prior account access restored |
| Delivery | Send direct, broadcast and retry a direct request | Only intended recipients see messages; retry creates one message and event |
| Compatibility | Block and unblock a former sub-admin | Account returns as an ordinary client |
| Interface | Open Clients on phone and desktop; cancel and confirm each action | Target and consequences are visible; failures allow retry |
| Device acceptance | Sign in with test clients on web and Android | Home and inbox receive the correct message; blocked sign-in is refused |

The SQL regression suite runs inside a disposable PostgreSQL database using fixture.sql, migrations 0001, 0002 and 0004, then test.sql. Production deployment and physical-device checks are separate acceptance steps.
