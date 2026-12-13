const autoMergeInstruction =
    'Người dùng đã đồng ý merge phần việc được giao sau khi các kiểm tra và '
    'review của project đều đạt. Hãy thực hiện trong phạm vi công việc được giao, '
    'không hỏi lại “có merge không?”. Vẫn phải tuân thủ các bước kiểm tra và review. '
    'Đồng ý này chỉ áp dụng cho session đã bật Auto merge, không kế thừa sang '
    'session mới, fork hoặc handoff.';

String promptWithAutoMerge(String text, {required bool enabled}) =>
    enabled ? '${text.trim()}\n\n$autoMergeInstruction'.trim() : text;

// Permission classification lives in the bridge. The app only submits the
// original tool/input to /automation/evaluate and displays its explanation.
const manualQuestionReason = 'cần bạn trả lời câu hỏi';
