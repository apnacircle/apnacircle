import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/app_colors.dart';
import '../core/language_service.dart';
import '../l10n/strings.dart';

/// First screen: English or Urdu. Shown once; changeable in Settings.
class LanguageSelectScreen extends StatelessWidget {
  const LanguageSelectScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'GigBlow Circle',
                textAlign: TextAlign.center,
                // v0.6.40: sunset purple wordmark.
                style: TextStyle(
                    fontSize: 36,
                    fontWeight: FontWeight.bold,
                    color: AppColors.purple),
              ),
              const SizedBox(height: 8),
              // Pre-locale picker: show the prompt in both languages,
              // each in its own script, as two separate lines.
              Text(
                tr(false, 'chooseLanguage'),
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 17),
              ),
              Text(
                tr(true, 'chooseLanguage'),
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 17),
              ),
              const SizedBox(height: 32),
              SunsetButton(
                onPressed: () => context
                    .read<LanguageService>()
                    .choose(const Locale('en')),
                child: const Padding(
                  padding: EdgeInsets.all(14),
                  child: Text('English', style: TextStyle(fontSize: 20)),
                ),
              ),
              const SizedBox(height: 16),
              FilledButton.tonal(
                onPressed: () => context
                    .read<LanguageService>()
                    .choose(const Locale('ur')),
                child: const Padding(
                  padding: EdgeInsets.all(14),
                  child: Text('اردو', style: TextStyle(fontSize: 20)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
