import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

/// Open the system browser through public Foundation/UIKit APIs. NSInvocation
/// dispatches the three-argument UIApplication method on the main thread; Dart's
/// UI isolate is not the UIKit thread. No plugin or native project edit is needed.
class IosBrowser {
  static bool isSupportedUri(Uri uri) {
    if (uri.host.isEmpty) return false;
    if (uri.scheme == 'https') return true;
    return uri.scheme == 'http' &&
        (uri.host == '127.0.0.1' || uri.host == 'localhost');
  }

  static void open(Uri uri) {
    if (!Platform.isIOS || !isSupportedUri(uri)) {
      throw UnsupportedError('Liên kết trình duyệt không được hỗ trợ.');
    }
    final runtime = DynamicLibrary.process();
    final allocate = runtime
        .lookupFunction<
          Pointer<Void> Function(IntPtr),
          Pointer<Void> Function(int)
        >('malloc');
    final free = runtime
        .lookupFunction<
          Void Function(Pointer<Void>),
          void Function(Pointer<Void>)
        >('free');
    final getClass = runtime
        .lookupFunction<
          Pointer<Void> Function(Pointer<Char>),
          Pointer<Void> Function(Pointer<Char>)
        >('objc_getClass');
    final registerSelector = runtime
        .lookupFunction<
          Pointer<Void> Function(Pointer<Char>),
          Pointer<Void> Function(Pointer<Char>)
        >('sel_registerName');
    final send = runtime.lookup<NativeFunction<Void Function()>>(
      'objc_msgSend',
    );
    final object0 = send
        .cast<
          NativeFunction<Pointer<Void> Function(Pointer<Void>, Pointer<Void>)>
        >()
        .asFunction<Pointer<Void> Function(Pointer<Void>, Pointer<Void>)>();
    final object1 = send
        .cast<
          NativeFunction<
            Pointer<Void> Function(Pointer<Void>, Pointer<Void>, Pointer<Void>)
          >
        >()
        .asFunction<
          Pointer<Void> Function(Pointer<Void>, Pointer<Void>, Pointer<Void>)
        >();
    final void0 = send
        .cast<NativeFunction<Void Function(Pointer<Void>, Pointer<Void>)>>()
        .asFunction<void Function(Pointer<Void>, Pointer<Void>)>();
    final void1 = send
        .cast<
          NativeFunction<
            Void Function(Pointer<Void>, Pointer<Void>, Pointer<Void>)
          >
        >()
        .asFunction<
          void Function(Pointer<Void>, Pointer<Void>, Pointer<Void>)
        >();
    final setArgument = send
        .cast<
          NativeFunction<
            Void Function(Pointer<Void>, Pointer<Void>, Pointer<Void>, UintPtr)
          >
        >()
        .asFunction<
          void Function(Pointer<Void>, Pointer<Void>, Pointer<Void>, int)
        >();
    final mainThread = send
        .cast<
          NativeFunction<
            Void Function(
              Pointer<Void>,
              Pointer<Void>,
              Pointer<Void>,
              Pointer<Void>,
              Bool,
            )
          >
        >()
        .asFunction<
          void Function(
            Pointer<Void>,
            Pointer<Void>,
            Pointer<Void>,
            Pointer<Void>,
            bool,
          )
        >();

    Pointer<Void> withCString(
      String value,
      Pointer<Void> Function(Pointer<Char>) action,
    ) {
      final bytes = utf8.encode(value);
      final memory = allocate(bytes.length + 1).cast<Uint8>();
      if (memory == nullptr) {
        throw StateError('Không đủ bộ nhớ để mở trình duyệt.');
      }
      try {
        memory.asTypedList(bytes.length + 1).setAll(0, [...bytes, 0]);
        return action(memory.cast<Char>());
      } finally {
        free(memory.cast<Void>());
      }
    }

    Pointer<Void> selector(String name) => withCString(name, registerSelector);
    Pointer<Void> cls(String name) => withCString(name, getClass);
    Pointer<Void> call(Pointer<Void> target, String name) =>
        object0(target, selector(name));
    final pool = call(call(cls('NSAutoreleasePool'), 'alloc'), 'init');
    try {
      final applicationClass = cls('UIApplication');
      final shared = selector('sharedApplication');
      final sharedSignature = object1(
        applicationClass,
        selector('methodSignatureForSelector:'),
        shared,
      );
      if (sharedSignature == nullptr) {
        throw StateError('Không mở được trình duyệt hệ thống.');
      }
      final sharedInvocation = object1(
        cls('NSInvocation'),
        selector('invocationWithMethodSignature:'),
        sharedSignature,
      );
      void1(sharedInvocation, selector('setTarget:'), applicationClass);
      void1(sharedInvocation, selector('setSelector:'), shared);
      mainThread(
        sharedInvocation,
        selector('performSelectorOnMainThread:withObject:waitUntilDone:'),
        selector('invoke'),
        nullptr,
        true,
      );
      final returned = allocate(sizeOf<Pointer<Void>>()).cast<Pointer<Void>>();
      if (returned == nullptr) {
        throw StateError('Không đủ bộ nhớ để mở trình duyệt.');
      }
      Pointer<Void> application;
      try {
        void1(
          sharedInvocation,
          selector('getReturnValue:'),
          returned.cast<Void>(),
        );
        application = returned.value;
      } finally {
        free(returned.cast<Void>());
      }
      final string = withCString(
        uri.toString(),
        (value) => object1(
          cls('NSString'),
          selector('stringWithUTF8String:'),
          value.cast<Void>(),
        ),
      );
      final url = object1(cls('NSURL'), selector('URLWithString:'), string);
      final open = selector('openURL:options:completionHandler:');
      final signature = object1(
        application,
        selector('methodSignatureForSelector:'),
        open,
      );
      if (application == nullptr || url == nullptr || signature == nullptr) {
        throw StateError('Không mở được trình duyệt hệ thống.');
      }
      final invocation = object1(
        cls('NSInvocation'),
        selector('invocationWithMethodSignature:'),
        signature,
      );
      void1(invocation, selector('setTarget:'), application);
      void1(invocation, selector('setSelector:'), open);
      final argument = allocate(sizeOf<Pointer<Void>>()).cast<Pointer<Void>>();
      if (argument == nullptr) {
        throw StateError('Không đủ bộ nhớ để mở trình duyệt.');
      }
      try {
        for (final entry in <int, Pointer<Void>>{
          2: url,
          3: call(cls('NSDictionary'), 'dictionary'),
          4: nullptr,
        }.entries) {
          argument.value = entry.value;
          setArgument(
            invocation,
            selector('setArgument:atIndex:'),
            argument.cast<Void>(),
            entry.key,
          );
        }
        void0(invocation, selector('retainArguments'));
        mainThread(
          invocation,
          selector('performSelectorOnMainThread:withObject:waitUntilDone:'),
          selector('invoke'),
          nullptr,
          true,
        );
      } finally {
        free(argument.cast<Void>());
      }
    } finally {
      void0(pool, selector('drain'));
    }
  }
}
