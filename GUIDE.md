# Using SiteSpool

1. Type or drop a website address and press Return.
2. Files are saved in `~/Sites/<host>`. Click **Choose…** to use another folder.
3. When it finishes, click the compass button to open the downloaded page.

By default SiteSpool follows links on the same host, with no limit on depth, and also fetches the images, styles and scripts that pages use from other hosts. Links are changed to work offline. Links to anything that wasn't downloaded lead to the live website.

## Continuing and updating

Download the same address to the same folder again. SiteSpool asks the server only for files that changed and carries on where it stopped. It uses the hidden file `.sitespool.json` in the website's folder for this. If you delete that file, everything is downloaded again.

To continue a stopped download as fast as possible, set *Replace existing files* to *Never*.

## Settings (⌘,)

| Section | Use it to |
|---|---|
| General | Choose when files are replaced, whether links are localized, and whether to create a PDF or log file |
| Limits | Stop at a number of levels or files, or skip small or large files |
| Addresses | Choose which links to follow, include or exclude addresses, read sitemaps |
| File Types | Save only some types, for example only images. Pages are still read to find links |
| Requests | Set connections, delay, retries, timeout, user agent, robots.txt and certificates |
| Webpages | Load pages in a web view first, for sites built with JavaScript |
| Patterns | Change page HTML or extract hidden addresses with regular expressions |

**Defaults** saves the current settings for new windows. Save a window (⌘S) to keep an address, queue and settings as a document.

## If something is missing

- **Few pages:** the site may be built with JavaScript. Turn on *Load pages in a web view first*.
- **Skipped files:** choose *Skipped* above the list to see the reason for each one.
- **Images missing:** add the attribute the site uses for lazy images under *Webpages*.
- **Errors 403 or 429:** use fewer connections and add a delay under *Requests*.

## Websites with a login

Choose **Download › Log In with Browser…**, log in, then download. Sign-out links are skipped automatically, but a crawl follows other links with your account. Exclude addresses that change or delete things first.

Simple HTTP logins are asked for when needed and can be saved in the keychain.

## From other apps

- Select an address in any app and choose **Services › Download with SiteSpool**.
- Open `sitespool:https://example.com` to fill in an address. It doesn't start by itself, because any website could contain such a link.

## Limits

- Forms, searches, logins and anything else that needs the server don't work offline.
- Streaming video (such as YouTube) isn't downloaded, only normal video files.
- In a created PDF, every webpage is one long page.
- Links inside scripts are found only with the web view option.

Download only what you are allowed to copy.
