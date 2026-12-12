// Transitional shell adapter. The available layouts and their stable command
// IDs come from Rust. The OS appearance is a separate, existing preference.
import 'package:flutter_hbb/models/platform_model.dart' show bind;
import '../i18n/i18n.dart';
import 'md_ui_style_state.dart';

abstract final class MdUiStyle {
  static final instance = MdUiStyleState(
    translate: tr,
    read: () => bind.mainGetCommonSync(key: 'md-native-ui-styles'),
    save: (id) async {
      await bind.mainSetLocalOption(key: 'md-ui-style', value: id);
      return bind.mainGetLocalOption(key: 'md-ui-style');
    },
  );
}
