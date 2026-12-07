# Session watchdog — API thuần cho task 083

Task 084 cung cấp `app/lib/core/opencode/session_watchdog.dart` và unit test.
Task 083 còn phải nối controller, UI, chính sách Auto access, thông báo và thao tác
dừng. Tính năng theo dõi này chưa xuất hiện trong app.

## Vòng đời và phạm vi danh tính

Tạo một `SessionWatchdog(serverId: ...)` cho mỗi server. Ngưỡng
`inactivityThreshold` mặc định 10 phút, có thể truyền giá trị dương khác vào
constructor. Mọi thao tác phụ thuộc thời gian đều nhận `now`; không có timer,
clock toàn cục, HTTP/SSH, callback thực hiện hành động hay thao tác bất đồng bộ.

`WatchdogSessionKey(backend, sessionId)` định danh một session trong server của
watchdog. ID session phải duy nhất trong một backend trên server đó. Quan hệ
`parentId` chỉ nối trong cùng backend. `WatchdogTarget` giữ `serverId` và model
`OpencodeSession` của chính chủ sở hữu, với các getter `backend`, `sessionId`,
`directory`, `key`. Tiêu đề, project ID và parent ID nằm trong `target.session`.
Directory rỗng được giữ nguyên và báo thiếu dữ liệu, không lấy đường dẫn của cha.

`update` kiểm tra `serverId` và backend của toàn bộ metadata trước khi đổi state.
Trộn server hoặc truyền metadata khác backend sẽ ném `ArgumentError`. Vì
`PendingRequest`/status không có backend/server, caller phải gắn đúng phạm vi khi
đưa chúng vào. Hai backend có thể có cùng session/request ID mà vẫn độc lập.

Gọi `reset()` khi bỏ server, đổi danh tính nguồn dữ liệu hoặc cần khởi tạo lại
toàn bộ bộ đếm. Reset dọn session, cạnh cha/con, request, tool, snooze, đợt cảnh
báo và dấu đã xoá. Không reset chỉ vì render hay reconnect thông thường: cần giữ
mốc tiến triển và danh tính đợt cảnh báo qua reconnect.

## Nhận snapshot và cập nhật

```dart
final watchdog = SessionWatchdog(
  serverId: 'server-a',
  inactivityThreshold: const Duration(minutes: 10),
);

watchdog.update(
  serverId: 'server-a',
  backend: AgentBackendId.opencode,
  now: now,
  sessions: sessions,                     // Iterable<OpencodeSession>
  statuses: statuses,                     // Map<String, OpencodeSessionStatus>
  progressRevisions: progressCounters,     // Map<String, int>
  runningTools: activeTools,               // Map<String, List<WatchdogTool>>
  permissions: allBackendPermissions,      // Iterable<PendingRequest>?
  questions: allBackendQuestions,          // Iterable<PendingRequest>?
  deletedSessionIds: confirmedDeletedIds,  // Iterable<String>
);
```

| Đầu vào | Hợp đồng |
|---|---|
| `sessions` | Patch metadata đầy đủ của từng session được đưa vào; ID lặp được gộp, bản cuối thắng. `parentId: null` nghĩa là session không có cha. Caller giữ field cũ khi chuẩn hoá một SSE metadata patch thiếu field. |
| `statuses` | Patch trạng thái đã đối soát. Thiếu một ID thì giữ trạng thái cũ. `type` thay đổi là tiến triển; `busy`/`retry` lặp lại và thay đổi riêng message text không phải tiến triển. |
| `progressRevisions` | Bộ đếm tăng theo session, mô tả thay đổi có thật sau đối soát; xem phần dưới. |
| `runningTools` | Mỗi ID có trong map thay thế tập tool đang chạy của session đó. Danh sách rỗng kết thúc tập tool; ID không có trong map giữ tập cũ. `WatchdogTool` chỉ giữ call/part ID ổn định, tên và `startedAt` tuỳ chọn. |
| `permissions`, `questions` | Mỗi danh sách khác `null` thay thế **toàn bộ** yêu cầu của loại đó trong backend, qua tất cả directory. `[]` xoá hết loại tương ứng; `null` giữ nguyên. Caller gộp snapshot theo directory và cập nhật asked/replied vào tập hiện tại trước khi truyền vào. |
| `deletedSessionIds` | Xác nhận deleted/404 theo đúng backend; được xử lý trước các patch khác trong cùng lần gọi. Vắng khỏi danh sách/snapshot không phải là đã xoá. |

Một request có khoá `(backend, sessionId, loại, requestId)`; ID lặp trong cùng
khoá không nhân đôi kết quả. Payload `PendingRequest` được giữ để caller dùng
model permission/question hiện có. Giữ quy ước model bất biến, không sửa map
`PendingRequest.data` sau khi truyền vào.

Request chưa có metadata vẫn được lưu với chủ sở hữu gốc. Chỉ khi metadata và
directory của chủ sở hữu đã biết, nó mới xuất hiện trong `pendingRequests` của
cây phù hợp. Không đặt request chưa rõ chủ vào chat đang mở. Yêu cầu của session
được xác nhận đã xoá được dọn ngay, cùng status/progress/tool/đợt cảnh báo của
session đó. Chỉ giữ một dấu đã xoá theo ID để snapshot muộn không làm nó sống lại;
dấu này tồn tại tới `reset()`. Xoá một node ngắt nhánh đó khỏi cây cha; con còn
tồn tại vẫn có thể được đánh giá độc lập bằng ID của chính nó.

Cây dùng chỉ mục cha → con và duyệt lặp có visited set. Có thể tìm con/cháu của
một cha chưa tải metadata qua `parentId` đã biết. Chu kỳ được báo bằng
`WatchdogDataGap.parentCycle`; mỗi session chỉ xuất hiện một lần trong kết quả.

## Cấp tín hiệu tiến triển và chống replay

Caller duy trì một số nguyên không âm theo `(server, backend, sessionId)`.
Khởi tạo `0` cùng snapshot lịch sử làm baseline; tăng số khi đã xác nhận có tin
mới, part mới, nội dung delta thực sự được áp dụng, kết quả tool hoặc thay đổi
ngữ nghĩa khác mà caller muốn tính là tiến triển. Ví dụ:

```dart
// Sau khi reducer/adapter đối soát xong dữ liệu mới của grandchild:
progressCounters['grandchild'] = progressCounters['grandchild']! + 1;
watchdog.update(
  serverId: 'server-a',
  backend: AgentBackendId.opencode,
  now: now,
  progressRevisions: {'grandchild': progressCounters['grandchild']!},
);
```

Watchdog chỉ chấp nhận revision lớn hơn mốc đã biết. Revision bằng hoặc thấp hơn
bị bỏ qua; lần đầu `0` không tạo tiến triển. Lần đầu là số dương được hiểu là
caller có bằng chứng tiến triển và ghi nhận tại `now`. Không tăng counter do
heartbeat, reconnect, polling, render, nạp thêm trang lịch sử hoặc nhận lại cùng
snapshot. Không khởi tạo lại counter trên reconnect. Nếu nguồn đổi và counter
không còn cùng không gian định danh thì reset watchdog và seed lại snapshot.

Đặc biệt, không truyền thẳng `ChatState.revision`, `Lane.updatedAt` hoặc
`Lane.lastActivityAt`: reducer hiện có có thể tăng chúng cho bản tin lặp hoặc
snapshot. Đối soát theo message/part/call ID và nội dung/trạng thái tuyệt đối.
Delta phải có định danh/offset ổn định từ caller hoặc đã được đối soát với prefix
và snapshot tuyệt đối trước khi tăng counter. Raw SSE delta không có offset tự
nó không phân biệt được replay với hai đoạn text giống nhau; watchdog không giữ
transcript để đoán thay caller. Snapshot/status cũ đến muộn phải được caller đối
soát trước khi truyền; watchdog chống replay bằng counter tăng và so sánh ngữ
nghĩa hiện tại, không tự dựng thứ tự SSE.

Thay đổi `status.type`, thêm/bớt call ID trong tập tool đang chạy, thêm/bớt danh
tính yêu cầu chờ cũng ghi nhận tiến triển. Lặp cùng tập request/tool không làm
mới thời gian. Metadata tên tool/start time bổ sung không tạo tiến triển. Chỉ
truyền tập tool đang chạy đã đối soát, không truyền một mẩu lịch sử phân trang
như thể đó là tập tool đầy đủ. Status đã biết và không busy/retry kết thúc công
việc của node và dọn tool cũ. Khi chưa có status, tool đang chạy là bằng chứng
có công việc; chỉ có request chờ thì chưa đủ để khẳng định đang chạy.

Tiến triển của mọi con/cháu đã biết đều được tính cho cha, kể cả con vừa hoàn
tất. Session mới được quan sát là busy hoặc đang chạy tool bắt đầu tính từ lúc
quan sát, không từ timestamp transcript cũ. Mọi mốc tiến triển dùng thời gian
nhận tín hiệu `now`, không tin timestamp server làm mốc im lặng. Watchdog giữ
thời gian local hiệu lực lớn nhất đã nhận, vì vậy đồng hồ lùi sẽ tạm đứng tới
khi bắt kịp; duration không âm và không giảm do clock rollback. `startedAt` của
tool chỉ dùng cho duration hiển thị, luôn chặn ở 0 nếu nằm trong tương lai.

## Đánh giá và ví dụ khác directory

```dart
watchdog.update(
  serverId: 'server-a',
  backend: AgentBackendId.opencode,
  now: now,
  sessions: const [
    OpencodeSession(id: 'parent', directory: '/repo'),
    OpencodeSession(id: 'child', parentId: 'parent', directory: '/repo/worktree'),
    OpencodeSession(id: 'grandchild', parentId: 'child', directory: '/other/repo'),
  ],
  statuses: const {
    'parent': OpencodeSessionStatus(type: 'busy'),
    'grandchild': OpencodeSessionStatus(type: 'busy'),
  },
  permissions: const [
    PendingRequest(id: 'permission-42', sessionId: 'grandchild'),
  ],
);
final report = watchdog.evaluate(
  backend: AgentBackendId.opencode,
  sessionId: 'parent',
  now: now,
);
final waiting = report.pendingRequests.single;
// waiting.kind == WatchdogAttentionKind.permission
// waiting.request.id == 'permission-42'
// waiting.request.sessionId == waiting.owner.sessionId == 'grandchild'
// waiting.owner.serverId == 'server-a'
// waiting.owner.directory == '/other/repo'
```

083 phải áp dụng Auto access hoặc trả lời thủ công cho `waiting.owner` cùng
request gốc này. Permission/question xuất hiện ngay, kể cả trước ngưỡng hoặc
trong thời gian hoãn cảnh báo im lặng.

`SessionWatchdogReport` gồm:

- `sessions`: metadata các node đã biết trong cây; `root` và `serverId` xác định
  phạm vi báo cáo.
- `pendingRequests`: cả permission và question của cha/con/cháu, với owner và
  payload gốc; mỗi request có `attention` riêng.
- `isRunning`, `lastProgressAt`, `quietFor`: cây có công việc theo bằng chứng đã
  biết và thời gian tính từ tiến triển/baseline quan sát gần nhất.
- `isStalled`: chỉ true khi cây còn công việc và `quietFor >= inactivityThreshold`.
  Idle/kết thúc toàn cây hoặc tiến triển mới làm hết trạng thái này. Đây là
  dấu hiệu không tiến triển, không kết luận chắc chắn agent/tool bị lỗi.
- `reasons`: danh sách có cấu trúc, có thể nhiều lý do đồng thời. Permission và
  question giữ `pendingRequest`; `toolRunning` giữ call ID/tên/start time và
  `elapsed`; `silentChild` xác định con đang chạy không có request/tool đã biết
  và đã im đủ ngưỡng. `insufficientData` có `dataGap` metadata/directory/status/
  activityDetails/parentCycle. Lý do có session key và owner nếu metadata đã biết.
- `inactivityAttention`, `snooze`, `attentions`: quản lý đợt thông báo bên dưới.
- `stopTargets`: kế hoạch đích dừng, không thực hiện hành động.

## Đợt thông báo và tiếp tục chờ

`WatchdogAttention` có `id`, `kind`, `since`. ID ổn định khi evaluate/render/poll
lặp cùng một đợt. Request mới có ID mới ngay khi được nhận; replay request giữ
ID cũ; request đã được giải quyết rồi xuất hiện lại tạo đợt mới. Mốc `since` là
lúc watchdog quan sát đợt đó. ID không tái sử dụng qua `reset()` của cùng instance;
phạm vi chống trùng cần gắn với vòng đời instance khi tạo watchdog mới.

Caller duyệt `report.attentions`, gửi thông báo một lần cho mỗi ID theo chính
sách notify hiện có và lưu tập ID đã gửi. Đọc/evaluate không tự đánh dấu đã thông
báo. Request giữ cùng ID khi hiển thị qua nhiều ancestor; nên chọn một root cần
theo dõi để tránh đồng thời gửi cảnh báo im lặng riêng cho cả cha và con.

```dart
final warning = report.inactivityAttention;
if (warning != null) {
  final accepted = watchdog.snooze(
    backend: report.root.backend,
    sessionId: report.root.sessionId,
    attentionId: warning.id,
    now: now,
  );
  // accepted == false nếu progress/đợt mới đã làm nút UI cũ hết hiệu lực.
}
```

Snooze chỉ nhận đợt im lặng đang có hiệu lực, hoãn thêm đúng một ngưỡng từ lúc
bấm. Bấm lại cùng ID không kéo dài snooze. Trong khoảng hoãn, `isStalled` có thể
vẫn true nhưng `inactivityAttention == null`; hãy dùng attention để quyết định
notify. `snooze.attention` ghi đúng đợt đã hoãn và `snooze.until` ghi hạn hoãn.
Tại đúng hạn, nếu cây vẫn im và còn chạy, một inactivity attention mới được tạo
một lần; bản ghi đợt hoãn trước vẫn còn trong báo cáo của khoảng im lặng hiện
tại. Tiến triển mới (gồm một đợt request chờ mới) kết thúc đợt im lặng cũ, xoá
snooze và bắt đầu tính ngưỡng lại. Quyền/câu hỏi mới luôn có attention riêng.

## Kế hoạch dừng và điểm nối cho 083

`report.stopTargets` chứa cha và con/cháu **còn chạy** theo bằng chứng hiện có,
mỗi đích đúng một lần với server/backend/directory của chính nó. Cha idle có
con busy thì chỉ con nằm trong kế hoạch. Session không liên quan/đã xoá bị loại.
Session thiếu metadata/directory được giữ dưới dạng lý do thiếu dữ liệu và
không tạo đích abort sai. Caller quyết định cách xử lý dữ liệu còn thiếu và thứ
tự dừng sau khi người dùng chọn dừng cả cây; watchdog không tự abort.

Các phần 083 cần triển khai sau khi 077 và 084 hoàn tất:

1. Sở hữu watchdog trong controller theo server, đưa metadata con/cháu qua tất cả
   directory/backend vào chỉ mục, giữ trạng thái khi snapshot chưa đủ. Chỉ đưa
   status của phiên đã chuẩn hoá; lỗi tải status không phải bằng chứng phiên đã
   kết thúc. Đưa deleted/404 được xác nhận vào `deletedSessionIds`.
2. Duy trì progress counter sau đối soát SSE/snapshot của 077; đưa tool đang chạy
   và tập pending toàn backend vào API. Watchdog không yêu cầu tải cả lịch sử.
3. Gọi evaluate bằng nhịp UI/controller hiện có, hiển thị yêu cầu, lý do, thời
   gian và thao tác chờ/dừng. Nối cài đặt ngưỡng ở nơi tạo watchdog.
4. Nối notify chống trùng theo attention ID, chính sách nền/foreground hiện có,
   Auto access theo đúng owner; lưu/clear ID theo vòng đời instance.
5. Sau lựa chọn của người dùng, caller thực hiện reply/abort theo target đã trả
   về. Kiểm tra lại dữ liệu tại thời điểm hành động nếu trạng thái đã thay đổi.

Chi phí lưu trữ: O(S + R + T + D), với metadata session/parent/counter, pending
request hiện tại, tool đang chạy và ID đã xoá; state mỗi root được evaluate chỉ
gồm vài scalar/attention/snooze. Không giữ transcript, delta hay lịch sử request.
Một evaluate duyệt O(S_cây + R_cây + T_cây), không đệ quy và không quét lại cây
cho từng node. Mỗi thay thế tập pending quét các node đã biết một lần. Reset
dọn toàn bộ state của server.

## Kiểm thử

Từ thư mục `app`, chạy `flutter test test/core/opencode/session_watchdog_test.dart`
và `flutter analyze`; cuối task chạy `scripts/verify.sh` từ gốc worktree. Test
dùng clock local có thể tiến/lùi trực tiếp, không chờ thật, có kiểm tra cây sâu,
vòng lặp, dữ liệu lệch thứ tự, replay, boundary ngưỡng, snooze, đợt thông báo,
tool và kế hoạch dừng. Zone test chặn việc tạo timer nền. File triển khai chỉ
import model/enum thuần, không có transport hoặc hàm abort/reply/notify.
