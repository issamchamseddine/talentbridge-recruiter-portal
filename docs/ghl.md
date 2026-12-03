# GoHighLevel pipeline

## What was tried on the course account

| Route | Result |
|---|---|
| Course API token, create an opportunity or a contact | 401 "The token is not authorized for this scope." The token can read (pipelines, contacts, opportunities) but not write. |
| Submitting the GHL form from n8n | HTTP 403 from the platform's bot protection (the browser sends a one-time Turnstile token). Not worked around. |
| CSV import | Not available on this seat. |
| **Inbound Webhook trigger in a GHL workflow** | **Works.** It is a premium trigger (a few cents per run) and was accepted on the account. |

## How the integration works

- The pipeline **IC - Candidate Pipeline** has the stages Shortlisted, Approved, Contacted, Replied, Interview, Placed, Rejected.
- Four GHL workflows exist, one per automatic stage. Each is: Inbound Webhook trigger, Create contact, Create or update opportunity (pipeline above, the stage of that workflow, "allow duplicate" off). The contact is created or updated by email, and the existing card is moved.
- n8n posts one JSON message to the workflow of the stage: `email, first_name, last_name, phone, full_name, role, opportunity_name ("<name> - <role>"), stage, score, cv_file, source`.
  - RC-2B: Shortlisted (when the shortlist is created) and Approved (when a recruiter clicks Approve).
  - RC-3: Contacted (after email 1) and Replied (when a real reply is detected).
- Interview, Placed and Rejected are set by a recruiter by moving the card in GHL.
- The portal reads GHL back (read-only token) and shows "In GHL: <stage>" next to each candidate, follows the manual stages, and marks "out of sync" if GHL disagrees with the database.

## Things to know

- GHL keeps one card per person; the portal compares GHL only with a person's most recent role.
- The webhook URLs are secrets and are left blank in the exported workflows.
- GHL validates phone numbers when a card is edited by hand; the made-up phones of the demo data can be rejected until corrected.
