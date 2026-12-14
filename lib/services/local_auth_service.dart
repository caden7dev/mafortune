import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:local_auth/local_auth.dart';
import 'package:flutter/foundation.dart';

class LocalAuthService {
  final FirebaseFirestore _firestore = FirebaseFirestore.instance;
  final FirebaseAuth _auth = FirebaseAuth.instance;
  final LocalAuthentication _localAuth = LocalAuthentication();
  
  static const String _lastActivityKey = 'last_activity_time';
  static const String _appClosedKey = 'app_was_closed';
  static const int _inactivityTimeoutMinutes = 5;

  static bool deverrouille = false;

  String _hashPin(String pin) {
    final bytes = utf8.encode(pin.trim());
    return sha256.convert(bytes).toString();
  }

  static Future<void> markAppClosed() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_appClosedKey, true);
    debugPrint('🔒 [LocalAuth] App marquée comme FERMÉE complètement');
  }

  static Future<void> clearAppClosedFlag() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_appClosedKey);
    debugPrint('🔓 [LocalAuth] Marqueur de fermeture effacé');
  }

  static Future<bool> wasAppClosed() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_appClosedKey) ?? false;
  }

  Future<void> savePin(String pin) async {
    final user = _auth.currentUser;
    if (user == null) throw Exception('Utilisateur non connecté');

    try {
      final hashedPin = _hashPin(pin);
      final prefs = await SharedPreferences.getInstance();
      
      await prefs.setBool('has_local_pin', true);
      await prefs.setString('last_connected_uid', user.uid);
      await prefs.setString('local_hashed_pin', hashedPin);

      await _firestore.collection('utilisateurs').doc(user.uid).set({
        'pin': hashedPin,
        'codePin': hashedPin, // Sauvegarde dans les deux champs pour compatibilité
        'pinCreatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
      
      debugPrint('✅ [SAVE PIN] Sauvegardé avec succès pour ${user.uid}');
    } catch (e, stack) {
      FirebaseCrashlytics.instance.recordError(e, stack, reason: 'Erreur sauvegarde PIN', fatal: false);
      debugPrint('❌ [SAVE PIN] Erreur: $e');
      throw Exception('Erreur lors de la sauvegarde du PIN');
    }
  }

  Future<bool> hasPin() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool('has_local_pin') == true) return true;

    final user = _auth.currentUser;
    if (user == null) return false;

    try {
      final doc = await _firestore.collection('utilisateurs').doc(user.uid).get(const GetOptions(source: Source.serverAndCache));
      final pin = doc.data()?['pin'] ?? doc.data()?['codePin'];
      return pin != null && pin.toString().isNotEmpty;
    } catch (e) {
      return false;
    }
  }

  Future<bool> verifyPin(String pin) async {
    final prefs = await SharedPreferences.getInstance();
    final localHashedPin = prefs.getString('local_hashed_pin');
    
    final cleanPin = pin.trim();
    final hashedInput = _hashPin(cleanPin);

    debugPrint('🔍 [VERIFY] Entrée utilisateur (brut) : "$cleanPin"');
    debugPrint('🔍 [VERIFY] Entrée utilisateur (hash) : "$hashedInput"');
    debugPrint('🔍 [VERIFY] Hash stocké localement    : "$localHashedPin"');

    // 1. Vérification locale prioritaire (Hors ligne, instantané)
    if (localHashedPin != null && localHashedPin == hashedInput) {
      debugPrint('🔐 [VERIFY] ✅ VALIDE (Mode Hors Ligne)');
      await updateLastActivity();
      await clearAppClosedFlag();
      return true;
    }

    debugPrint('⚠️ [VERIFY] Échec local. Tentative de fallback Firebase...');
    
    // 2. Fallback Firestore : On attend que Firebase se connecte (CORRECTION DU BUG)
    User? user = _auth.currentUser;
    if (user == null) {
      debugPrint('⏳ [VERIFY] Firebase null, on attend la restauration (max 8s)...');
      user = await _auth.authStateChanges().first.timeout(
        const Duration(seconds: 8),
        onTimeout: () {
          debugPrint('⚠️ [VERIFY] Timeout Firebase atteint.');
          return _auth.currentUser;
        },
      );
    }

    if (user == null) {
      debugPrint('❌ [VERIFY] Échec total : Firebase reste null après 8s.');
      return false; 
    }

    try {
      final doc = await _firestore.collection('utilisateurs').doc(user.uid).get(const GetOptions(source: Source.serverAndCache));
      
      // On récupère le PIN stocké (qu'il soit dans 'pin' ou 'codePin')
      final storedPin = (doc.data()?['pin'] ?? doc.data()?['codePin'])?.toString();
      
      debugPrint('🔍 [VERIFY] PIN stocké dans Firestore : "$storedPin"');

      // 🔥 COMPATIBILITÉ MAXIMALE : On vérifie si ça matche en texte clair OU en haché
      final isPlainTextMatch = (storedPin == cleanPin);
      final isHashedMatch = (storedPin == hashedInput);
      final isValid = isPlainTextMatch || isHashedMatch;
      
      if (isValid) {
        debugPrint('🔐 [VERIFY] ✅ VALIDE (Via Firebase)');
        
        // 🔥 AUTO-RÉPARATION : On sauvegarde le bon hash localement pour que la prochaine fois soit instantanée
        if (localHashedPin != hashedInput) {
          debugPrint('💾 [VERIFY] Auto-réparation : Sauvegarde du hash local pour les prochaines fois...');
          await prefs.setString('local_hashed_pin', hashedInput);
          await prefs.setBool('has_local_pin', true);
        }
        
        await updateLastActivity();
        await clearAppClosedFlag();
        return true;
      } else {
        debugPrint('❌ [VERIFY] INVALIDE. Le code ne correspond ni en texte clair, ni en haché.');
        return false;
      }
    } catch (e, stack) {
      FirebaseCrashlytics.instance.recordError(e, stack, reason: 'Erreur vérification PIN Firestore', fatal: false);
      debugPrint('❌ [VERIFY] Erreur Firestore: $e');
      return false;
    }
  }

  Future<void> clearPin() async {
    final user = _auth.currentUser;
    if (user == null) return;

    try {
      await _firestore.collection('utilisateurs').doc(user.uid).update({
        'pin': FieldValue.delete(),
        'codePin': FieldValue.delete(),
        'pinCreatedAt': FieldValue.delete(),
      });
      
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('has_local_pin');
      await prefs.remove('local_hashed_pin');
      
      debugPrint('✅ [CLEAR PIN] Supprimé de Firebase et Local');
    } catch (e) {
      debugPrint('❌ [CLEAR PIN] Erreur: $e');
    }
    await clearActivity();
  }

  Future<void> updateLastActivity() async {
    deverrouille = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_lastActivityKey, DateTime.now().millisecondsSinceEpoch);
    debugPrint('💾 [LocalAuth] Activité mise à jour (App déverrouillée)');
  }

  Future<bool> isInactive() async {
    final prefs = await SharedPreferences.getInstance();
    final lastActivity = prefs.getInt(_lastActivityKey);
    if (lastActivity == null) return true;
    
    final now = DateTime.now().millisecondsSinceEpoch;
    final minutes = (now - lastActivity) / (1000 * 60);
    return minutes >= _inactivityTimeoutMinutes;
  }

  Future<void> clearActivity() async {
    deverrouille = false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_lastActivityKey);
    await prefs.remove('last_connected_uid');
    await prefs.remove(_appClosedKey);
    debugPrint('🗑️ [LocalAuth] Session et activité effacées');
  }

  Future<bool> isBiometricAvailable() async {
    return await _localAuth.canCheckBiometrics && await _localAuth.isDeviceSupported();
  }

  Future<bool> authenticateWithBiometrics() async {
    try {
      final isAuthenticated = await _localAuth.authenticate(
        localizedReason: 'Vérifiez votre identité pour accéder à MaFortune',
        options: const AuthenticationOptions(stickyAuth: true, biometricOnly: true),
      );
      if (isAuthenticated) {
        await updateLastActivity();
        await clearAppClosedFlag();
      }
      return isAuthenticated;
    } catch (e) {
      return false;
    }
  }
}