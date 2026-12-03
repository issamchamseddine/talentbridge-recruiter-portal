# TalentBridge recruiter copilot

A hiring copilot for a remote-staffing agency. A recruiter works in Slack, and every step that reaches a candidate needs one click on **Approve**.

**Live portal:** https://talentbridge-recruiter-portal.vercel.app/

## What it does

| Step | How |
|---|---|
| Client call transcript becomes a job description | Paste the transcript in `#new-roles`. Gemini writes the job description and the search requirements; it is posted in Slack with **Approve / Reject**. Vague or contradictory statements are listed as "please confirm with the client". |
| Every CV is searchable | Upload CVs (PDF or Word) through the n8n form. Text is extracted, scanned CVs are read by AI vision, Gemini turns each CV into structured facts (skills with years, languages, location), and a database function stores them. A newer CV of the same person replaces the old one; duplicates and older versions are ignored. The original file is stored too, so every CV can be opened. |
| Ask in plain English | Ask in `#ask-candidates` (and follow up inside the thread). Gemini only turns the question into requirements; plain code filters, scores (0-100) and writes the reason from stored facts, so it cannot invent a candidate. |
| Shortlist, approval, outreach | Approving a job description creates the shortlist (best 5, each with score, 2-line reason and the CV it came from). Approving candidates starts a 3-email sequence that stops when the candidate replies. |
| GoHighLevel pipeline | The copilot moves a person's card through Shortlisted, Approved, Contacted and Replied automatically. Interview, Placed and Rejected are set by a recruiter by moving the card in GHL. |
| Portal | Open roles with shortlists, candidates per stage (live), flagged CVs with a Mark as checked button, and the bot's test score. |

## Pipeline stages and who sets them

| Stage | Set by | Where |
|---|---|---|
| Shortlisted | the copilot, when the shortlist is created | database and GHL |
| Approved | the copilot, when a recruiter clicks Approve | database and GHL |
| Contacted | the copilot, after email 1 is sent | database and GHL |
| Replied | the copilot, when a real reply is detected | database and GHL |
| Interview, Placed, Rejected | a recruiter, by moving the card in GHL | GHL; the portal follows |

## The real work (rules the system follows)

- Nothing reaches a candidate or a client until a recruiter clicks Approve. Outreach only touches Approved candidates. While test mode is on, every email is delivered to the recruiter's own inbox.
- No good match: the bot says "No suitable candidate found" and names nobody. A place that no CV lists is reported as such. If the AI service is down, the bot falls back to keyword matching and says so.
- Every recommendation names the CV file it came from, with a link that opens it.
- Unreadable CVs are never skipped silently: they are flagged in the upload summary in Slack, in search answers and in the portal. Scanned CVs are read by OCR and stay flagged until a recruiter marks them as checked.
- A reply means a message that we did not send and that is not a bounce or an automatic reply. A bounce stops the sequence and is reported in Slack.

## Architecture

```
Slack (#new-roles, #ask-candidates, buttons)
        |
      n8n  ---- Gemini (reads CVs, reads questions, writes job descriptions)
        |
    Supabase (Postgres + CV file storage)  <----  Portal (this repo, Vercel)
        |
   Gmail (outreach)      GoHighLevel (candidate pipeline, via Inbound Webhook workflows)
```

## Repository

- `index.html`, `api/` : the portal (static page plus two serverless functions). `api/data.js` reads the database and GHL; `api/check.js` marks a scanned CV as checked (needs the access code).
- `sql/01_install_all.sql` : the whole database (tables prefix `rc_`, functions for storing CVs, approvals, outreach, portal helpers).
- `n8n/` : the six workflows: RC-1 CV Intake, RC-S Search Engine, RC-2A Slack Events, RC-2B Slack Actions, RC-3 Outreach, RC-4 Test Runner.
- `docs/` : design decisions and the GoHighLevel notes.

## Scoring method

`score = 60` (meets every must-have) `+ up to 20` (experience beyond the minimum) `+ up to 10` (total years of experience) `+ up to 10` (nice-to-haves). Anyone missing a must-have is never shown. Equivalent skills match each other (for example executive support and calendar and inbox management).

## Setup

1. **Supabase:** run `sql/01_install_all.sql` in the SQL Editor. Create a public storage bucket named `cvs`.
2. **n8n:** import the six workflows. Set the credentials (Supabase API, Google Gemini API, Slack bot token as Header Auth, Gmail OAuth2). In each workflow's config node (Bot Config, or the code at the top of Split Files / Build Parse Request) set the Supabase URL, the Gemini model names, and the webhook URLs listed below.
3. **Slack:** an app with scopes `chat:write`, `chat:write.public`, `channels:history`, `channels:read`; Event Subscriptions (`message.channels`) pointing to RC-2A; Interactivity pointing to RC-2B. Socket Mode must be off. Invite the bot to the channels.
4. **GoHighLevel:** create the pipeline `IC - Candidate Pipeline` with the stages above. Create four workflows, each with an Inbound Webhook trigger, a Create contact action and a Create or update opportunity action fixed to one stage (Shortlisted, Approved, Contacted, Replied). Put their URLs in RC-2B (`ghl_webhook_shortlisted`, `ghl_webhook_approved`) and RC-3 (`ghl_webhook_contacted`, `ghl_webhook_replied`). See `docs/ghl.md`.
5. **Vercel:** import this repo (framework: Other) and add `SUPABASE_URL`, `SUPABASE_SERVICE_KEY`, `ACTION_CODE`, `GHL_TOKEN` (read-only is enough), optionally `GHL_LOCATION_ID` and `GHL_PIPELINE_NAME`.

## Changing the AI model (if Gemini is busy or its daily quota is used up)

| Where | What to change |
|---|---|
| RC-2A, node **Bot Config** | `gemini_model` (job descriptions, first try) and `gemini_model_backup` (second try) |
| RC-S, node **Build Parse Request**, first lines | `GEMINI_MODEL` (reads every question and every shortlist search) |
| RC-1, node **Split Files**, first lines | `gemini_model` (reads CVs) |

Each Gemini model has its own free quota, so switching to another model name usually fixes a "limit reached" error.

## Test results

The test page shows 10 questions with known right answers, taken from the answer key of the generated data set (55 people in 60 files, with a scanned CV, duplicates and updated CVs), and the score of the last run. The few-shot examples inside the question parser use different skills from the 10 questions. The real bot scored 10/10.

## Security notes

- The Supabase service key and the GHL token live only in Vercel and n8n credentials. Tables have row level security on with no public policies.
- The portal's read endpoint is public because the demo data is fake; write actions need the access code.
- Slack request signatures are not verified in this version; production use should add it.
- The GoHighLevel webhook URLs are secrets: they are blank in the exported workflows.

## Known limits

- The course GoHighLevel API token is read-only, so cards are created through GHL's own Inbound Webhook workflows instead (a paid trigger, a few cents per run).
- GHL keeps one card per person. A person shortlisted for two roles has one card that follows the latest change; the portal says so.
- Google keeps Gmail connections of apps in testing mode for 7 days: reconnect Gmail before sending.
