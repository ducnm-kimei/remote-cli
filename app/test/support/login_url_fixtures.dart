// OAuth query layout from agy's interactive login, with dummy values only.
String googleLoginUrl() =>
    'https://accounts.google.com/o/oauth2/auth?access_type=offline'
    '&client_id=${'fixture-client'.padRight(73, 'x')}'
    '&code_challenge=${'fixture-challenge'.padRight(43, 'c')}'
    '&code_challenge_method=S256&prompt=consent'
    '&redirect_uri=https%3A%2F%2Fantigravity.google%2Foauth-callback'
    '&response_type=code'
    '&scope=https%3A%2F%2Fwww.googleapis.com%2Fauth%2Fcloud-platform'
    '+https%3A%2F%2Fwww.googleapis.com%2Fauth%2Fuserinfo.email'
    '+https%3A%2F%2Fwww.googleapis.com%2Fauth%2Fuserinfo.profile'
    '+https%3A%2F%2Fwww.googleapis.com%2Fauth%2Faicode+openid'
    '&state=${'fixture-state'.padRight(22, 's')}';

const claudeLoginUrl =
    'https://claude.ai/oauth/authorize?client_id=fixture-client'
    '&response_type=code&redirect_uri=https%3A%2F%2Fclaude.ai%2Foauth%2Fcallback'
    '&state=fixture';

// Claude Code 2.1.337 PTY output at 120 columns, with a dummy 45-character token.
const claudeShortLoginUrl =
    'https://claude.ai/oauth/authorize?'
    'fixture_0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ-';
const claudeShortLoginOutput =
    'Opening browser to sign in…\r\n'
    "If the browser didn't open, visit:\r\n"
    '\x1b]8;;$claudeShortLoginUrl\x07'
    '\x1b[94m$claudeShortLoginUrl\x1b[39m'
    '\x1b]8;;\x07\r\n'
    'Paste code here if prompted >';

const arbitraryLoginUrl =
    'https://login.example.invalid/custom/entry?new-format&ticket=fixture.v3+extra#account';

String hyperlinkLoginOutput(
  String target, {
  String label = 'Mở liên kết đăng nhập',
  String terminator = '\x07',
}) =>
    'Opening browser to sign in…\r\n'
    "If the browser didn't open, visit:\r\n"
    '\x1b]8;;$target$terminator\x1b[94m$label\x1b[39m'
    '\x1b]8;;$terminator\r\nPaste code here if prompted >';

List<String> loginUrlLines(String url, {int width = 119}) => [
  for (var offset = 0; offset < url.length; offset += width)
    url.substring(
      offset,
      offset + width < url.length ? offset + width : url.length,
    ),
];

String wrappedLoginUrl(String url) =>
    '${loginUrlLines(url).join('\r\n')}\r\nThen paste the authorization code, or the full URL of the page you land on: ';
