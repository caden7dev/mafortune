import 'package:flutter/material.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_native_splash/flutter_native_splash.dart';
import '../../services/local_auth_service.dart';
import 'onboarding_screen.dart';

class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _checkAppStatus());
  }

  Future<void> _checkAppStatus() async {
    try {
      final stopwatch = Stopwatch()..start();
      debugPrint('🔍 [SPLASH] === DÉBUT DE LA VÉRIFICATION ===');

      final prefs = await SharedPreferences.getInstance();
      final savedUid = prefs.getString('last_connected_uid');
      
      // 1. Si aucune session locale n'existe, on va au login (première ouverture ou déconnexion manuelle)
      if (savedUid == null || savedUid.isEmpty) {
        debugPrint('👋 ACTION : Redirection vers Login (Aucune session locale)');
        if (!mounted) return;
        FlutterNativeSplash.remove();
        Navigator.pushReplacementNamed(context, '/login');
        return;
      }

      // Maintenir le splash au moins 1.5s pour une transition fluide (affichage du logo)
      final remaining = const Duration(milliseconds: 1500) - stopwatch.elapsed;
      if (remaining > Duration.zero) await Future.delayed(remaining);
      if (!mounted) return;

      final wasClosed = await LocalAuthService.wasAppClosed();
      User? user = FirebaseAuth.instance.currentUser;

      // 🔥 LOGIQUE INFAILLIBLE :
      // On demande le PIN si :
      // A) L'app a été explicitement marquée comme fermée (wasClosed == true)
      // B) OU l'utilisateur Firebase est null (cold start lent ou processus tué par l'OS Android)
      // Dans les deux cas, le PIN fonctionne hors ligne grâce à 'local_hashed_pin'.
      if (wasClosed || user == null) {
        debugPrint('🔒 ACTION : Demande du PIN obligatoire (Fermeture détectée ou session Firebase non restaurée)');
        FlutterNativeSplash.remove();
        Navigator.pushReplacementNamed(context, '/pin_verify');
        return; // STOP ICI
      }

      // 2. Sinon, tout va bien : l'app était juste en arrière-plan et la session Firebase est toujours en mémoire.
      debugPrint('🚀 ACTION : Redirection vers Dashboard (Session active en mémoire)');
      FlutterNativeSplash.remove();
      Navigator.pushReplacementNamed(context, '/dashboard');
      
      debugPrint('🔍 [SPLASH] === FIN ===');

    } catch (e, stack) {
      debugPrint('❌ [SPLASH] ERREUR : $e');
      if (mounted) {
        FlutterNativeSplash.remove();
        Navigator.pushReplacementNamed(context, '/login');
      }
    }
  }

  @override
  Widget build(BuildContext context) => const Scaffold(backgroundColor: Colors.white, body: SizedBox.shrink());
}