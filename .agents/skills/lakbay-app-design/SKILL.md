\---

name: lakbay-app-design

description: >

&#x20; Design system, UI architecture, Supabase schema rules, and domain logic for a

&#x20; Duolingo-inspired collaborative travel management web application. Use this

&#x20; skill whenever building, refactoring, or styling pages, components, database

&#x20; migrations, or user flows for this application.

\---



\# Travel App Design \& Architecture System



You are overhauling a collaborative trip-management web application backed by Supabase and Discord OAuth. Every UI component, layout decision, and database query must strictly follow the visual system, anti-clutter rules, and functional specs below.



\---



\## 1. Visual Identity \& Styling (Duolingo-Inspired)



Adopt Duolingo’s tactile, bold, high-contrast aesthetic while keeping all copy formal, direct, and professional.



\* \*\*Typography:\*\* Use rounded geometric sans-serif fonts (`Nunito` or `DIN Next Rounded` for headings; `Inter` or `Nunito Sans` for body and tabular numbers). Apply `font-variant-numeric: tabular-nums` to all currency (`PHP` / `₱`), countdowns, and unit costs.

\* \*\*Color Palette:\*\*

&#x20; \* Primary Action / Brand Green: `#58CC02` (Shadow/Border: `#58A700`)

&#x20; \* Secondary Info / Interactive Blue: `#1CB0F6` (Shadow/Border: `#1899D6`)

&#x20; \* Highlight / Warning Gold: `#FFC800` (Shadow/Border: `#E5A500`)

&#x20; \* Destructive / Debt Alert Red: `#FF4B4B` (Shadow/Border: `#EA2B2B`)

&#x20; \* Surface \& Canvas: Pure white `#FFFFFF` cards on `#F7F7F7` light canvas; `#E5E5E5` crisp 2px borders.

&#x20; \* Text: `#3C3C3C` primary charcoal; `#777777` secondary slate.

\* \*\*3D Tactile Buttons \& Cards:\*\*

&#x20; \* Every primary and secondary button must use a solid `2px` border and a `4px` solid bottom border (`border-b-4`) that depresses (`translate-y-\[2px] border-b-2`) on `:active`.

&#x20; \* Standardize button heights, padding, border radii (`rounded-2xl`), and font weights across the entire app. Never mix flat buttons with 3D tactile buttons.

&#x20; \* Custom Duolingo-style flat vector mascot/character illustrations may be used sparingly on the logged-out landing page, empty states, and trip onboarding modal.

\* \*\*Tone \& Copy:\*\*

&#x20; \* Formal, concise, and functional. Eliminate filler words, marketing fluff, and conversational tutorials.



\---



\## 2. Strict UI Bans \& Layout Rules



1\. \*\*Ban Eyebrow Texts:\*\* Never place small uppercase labels, category tags, or kicker text above main headlines. Let the main headline stand alone.

2\. \*\*Ban Fake UI Badges:\*\* Never render decorative status pills, glowing dots, or system tags (e.g., `"Status: Active"`, `"v2.0"`, `"Live"`) unless bound to real-time database state. Do not cluster badges in the top-right corner.

3\. \*\*Break the Rule of Three:\*\* Never use three-column feature grids or three-step marketing cards. Use asymmetric splits, two-column layouts, or single-column editorial flows.

4\. \*\*Logged-Out State:\*\* Hide the navigation sidebar completely when logged out. Render a full-viewport, colorful Duolingo-green/blue landing screen with direct Discord OAuth login—not a centered login card floating on a blank background.

5\. \*\*Responsive Shell (Logged-In):\*\*

&#x20;  \* \*\*Desktop / Wide Screens:\*\* Fixed left sidebar displaying \*\*icon + label\*\* for the 4 core tabs (`Overview`, `Plan`, `Budget`, `Forum`), paired with a clean top header housing the active trip switcher and secondary low-frequency views (`Trip Settings`, `User Profile`).

&#x20;  \* \*\*Mobile / Vertical Screens:\*\* Hide the left sidebar. Render a fixed bottom navigation bar displaying \*\*icons only\*\* for the 4 core tabs, keeping `Trip Settings` and `User Profile` accessible from the top header.



\---



\## 3. Core Views \& Functional Architecture



\### A. Onboarding \& Payment Preferences (Trip Join Flow)

\* Triggered immediately when a user joins a trip via invite link or alphanumeric code.

\* \*\*Identity Step:\*\* Prompt for an optional trip \*\*Nickname\*\* (defaults to Discord username) and optional profile picture override.

\* \*\*Payment Methods (Up to 3, Ranked by Preference):\*\*

&#x20; \* Display an explicit, concise notice explaining that these details are shown to trip members who owe them money.

&#x20; \* Fields per method: \*\*Mode\*\* (`Cash`, `MariBank`, `Maya`, `GoTyme`, `GCash`, `BDO`, `BPI`, or `Others: \[custom text]`), \*\*Account Name\*\*, \*\*Account Number\*\*, and \*\*QR Code Image URL\*\* (instruct users to upload their receiving QR image to Imgur or a trusted image host and paste the direct link).



\### B. Overview (Dashboard)

\* \*\*Top Priority:\*\* User-specific net balances (`You owe` / `Owed to you` in `PHP`) and quick settle-up targets showing the creditor's ranked payment methods and QR code.

\* \*\*Trip Header:\*\* Live countdown to trip start date and core trip dates/destination details.

\* \*\*User Activity:\*\* Filtered list of transactions paid by or involving the current user.



\### C. Plan (Itinerary + Food \& Grocery Module)

\* \*\*Itinerary:\*\* Day-by-day schedule supporting multiple ordered stops per day and explicit transportation modes between stops.

\* \*\*Food Module — Ingredients Registry:\*\* Table to register store-bought ingredients (`Name`, `Package Size`, `Store Unit` e.g., g, ml, pcs, `Package Cost PHP`), automatically computing `Derived Unit Cost`.

\* \*\*Food Module — Recipes:\*\* Assign one or more trip members to a dish. Select registered ingredients and required quantities to auto-calculate total dish cost and per-person ingredient contribution.

\* \*\*Grocery List:\*\* Automatically derived view aggregating and summing total required ingredient quantities and estimated package counts/costs across all planned recipes for the trip.



\### D. Budget (Expenses, Settlements \& Logs)

\* \*\*Desktop Layout:\*\* Render \*\*Expenses\*\* and \*\*Payments\*\* side by side in a two-column split; stack cleanly with segmented controls on mobile.

\* \*\*Button Consistency:\*\* `Add Expense` and `Record Payment` buttons must share identical size, shape, typography, and tactile border styling.

\* \*\*Expenses:\*\*

&#x20; \* Fields: `Item Name`, `Price (PHP)`, `Paid By` (supports single payer, multiple split payers, or `Free`), `Shared By` (defaults to Everyone; supports individuals, `People Groups`, or combinations), and `Tags` (configured in Trip Settings with custom color and icon).

&#x20; \* \*\*Group Deduplication Rule:\*\* When expanding `People Groups` and individual selections into responsible users, always deduplicate user IDs (`Set<user\_id>`) so a person belonging to multiple selected groups is never charged twice.

&#x20; \* \*\*Dynamic Derived Share:\*\* Display uneditable `Price per Person`, recalculated dynamically whenever an expense is edited.

\* \*\*Debt Simplification Engine:\*\* Net all expenses and recorded payments per member, identify creditors (owed money) and debtors, and compute minimal settlement transfers displaying the creditor's preferred payment mode and QR code.

\* \*\*Payments:\*\*

&#x20; \* Anyone in the trip can log a payment (even third parties).

&#x20; \* Fields: `Payer` (dropdown, defaults to current user), `Payee` (dropdown, defaults to blank; block submission if blank), `Amount (PHP)`, `Mode of Payment`, and `Reference Number` (optional; disabled and cleared when mode is `Cash`).

\* \*\*Audit Logs:\*\* Immutable activity feed recording every `create`, `update`, and `delete` action across Expenses and Payments. \*\*Only the Trip Owner\*\* has permission to delete log entries.



\### E. Forum

\* Threaded discussions with rich \*\*live-formatting Markdown editor\*\* (renders bold, italics, headings, lists, and code inline as the user types, Discord-style).

\* Supports emoji message reactions and an expandable edit/deletion log per thread/post.



\### F. Secondary Views: Trip Settings \& User Profile

\* \*\*Trip Settings:\*\*

&#x20; \* Edit trip name, dates, and custom \*\*Expense Tags\*\* (name, color, icon).

&#x20; \* \*\*People \& Offline Members:\*\* Manage active Discord-authenticated members and allow admins to manually register \*\*non-app / offline participants\*\* (placeholder profiles included in itinerary, recipes, and budget splits).

&#x20; \* \*\*People Groups:\*\* Create reusable named groups of trip members for fast expense splitting.

&#x20; \* \*\*Granular Admin Permissions:\*\* Invite members as `Admin` or `Member`. Provide a categorized matrix of permission toggles controlled exclusively by the `Trip Owner` (e.g., \*Budget:\* edit/delete others' expenses, manage tags; \*Plan:\* edit itinerary, manage recipes; \*Members:\* register offline users, generate admin invites; \*Forum:\* pin/delete threads).

\* \*\*User Profile:\*\* Manage global avatar, display name, bio, and default ranked payment methods.



\---



\## 4. Supabase Database \& SQL Guidelines



\* Always preserve existing Supabase authentication (`auth.users` linked via Discord OAuth) and migrate existing tables safely using idempotent SQL (`ALTER TABLE ... ADD COLUMN IF NOT EXISTS`, `CREATE TABLE IF NOT EXISTS`).

\* Enforce Row Level Security (RLS) on all trip tables:

&#x20; \* Verify trip membership via a helper function `is\_trip\_member(trip\_id)`.

&#x20; \* Enforce granular admin permissions in RLS policies or secure RPCs by checking `trip\_members.role` and the trip's `admin\_permissions` JSONB configuration.

&#x20; \* Restrict `DELETE` on `budget\_audit\_logs` strictly to `trips.owner\_id = auth.uid()`.

\* Whenever modifying schema, output clean, runnable PostgreSQL migration blocks with indexes on foreign keys (`trip\_id`, `user\_id`, `expense\_id`).



