import 'dart:async';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart'; // ✅ AJOUTÉ POUR FirebaseAuth
import 'package:flutter/foundation.dart';
import '../models/transaction_model.dart';

class TransactionService {
  static final TransactionService _instance = TransactionService._internal();
  factory TransactionService() => _instance;
  TransactionService._internal();

  final FirebaseFirestore _db = FirebaseFirestore.instance;

  final StreamController<void> _transactionUpdatedController = StreamController<void>.broadcast();
  Stream<void> get transactionUpdatedStream => _transactionUpdatedController.stream;

  void notifyListeners() {
    if (!_transactionUpdatedController.isClosed) {
      _transactionUpdatedController.add(null);
    }
  }

  // ─── CACHE MÉMOIRE ───────────────────────────────────────────────────────────
  final Map<String, List<TransactionModel>> _cache = {};
  final Map<String, DateTime> _cacheTimestamps = {};
  static const Duration _cacheDuration = Duration(minutes: 2);

  bool _isCacheValid(String key) {
    final ts = _cacheTimestamps[key];
    if (ts == null) return false;
    return DateTime.now().difference(ts) < _cacheDuration;
  }

  void _setCache(String key, List<TransactionModel> data) {
    _cache[key] = List<TransactionModel>.from(data);
    _cacheTimestamps[key] = DateTime.now();
  }

  void invalidateCache(String commercantId) {
    _cache.removeWhere((key, _) => key.contains(commercantId));
    _cacheTimestamps.removeWhere((key, _) => key.contains(commercantId));
  }

  // ─── RECALCUL DU SOLDE (Pour garantir la cohérence en cas de doute) ─────────
  Future<double> recalculerSolde(String commercantId) async {
    try {
      final transactions = await getTransactionsByCommercant(commercantId, forceRefresh: true);
      double solde = 0;
      for (var t in transactions) {
        solde += t.impactSolde; 
      }

      // Mise à jour atomique du solde
      await _db.collection('utilisateurs').doc(commercantId).update({
        'soldeActuel': solde,
      });

      return solde;
    } catch (e) {
      debugPrint('Erreur recalculSolde: $e');
      return 0;
    }
  }

  // ─── ADD TRANSACTION (CORRIGÉ AVEC AWAIT ET TRANSACTION) ─────────────────────
  Future<TransactionModel> addTransaction(TransactionModel transaction) async {
    try {
      // 🔥 VÉRIFICATION CRUCIALE : On ne peut PAS écrire sans session Firebase active
      final user = FirebaseAuth.instance.currentUser;
      if (user == null) {
        throw Exception("SESSION_EXPIRED");
      }

      final docRef = _db.collection('transactions').doc();
      final transactionEnregistree = transaction.copyWith(
        id: docRef.id,
        dateModification: DateTime.now(),
      );

      // On attend que l'écriture soit terminée
      await docRef.set(transactionEnregistree.toFirestore());

      // Mise à jour atomique du solde
      await _db.runTransaction((firestoreTransaction) async {
        final userRef = _db.collection('utilisateurs').doc(transactionEnregistree.commercantId);
        firestoreTransaction.update(userRef, {
          'soldeActuel': FieldValue.increment(transactionEnregistree.impactSolde),
        });
      });

      invalidateCache(transactionEnregistree.commercantId);
      notifyListeners();

      return transactionEnregistree;
    } catch (e) {
      debugPrint('Erreur addTransaction: $e');
      rethrow;
    }
  }

  // ─── GET TRANSACTIONS ────────────────────────────────────────────────────────
  Future<List<TransactionModel>> getTransactionsByCommercant(
    String commercantId, {
    int? limit,
    bool forceRefresh = false,
  }) async {
    final cacheKey = '${commercantId}_all';

    if (forceRefresh) invalidateCache(commercantId);

    List<TransactionModel> cut(List<TransactionModel> l) =>
        (limit != null && limit < l.length) ? l.sublist(0, limit) : l;

    if (!forceRefresh && _isCacheValid(cacheKey) && _cache.containsKey(cacheKey)) {
      return cut(_cache[cacheKey]!);
    }

    if (!forceRefresh) {
      try {
        final snap = await _db
            .collection('transactions')
            .where('commercantId', isEqualTo: commercantId)
            .get(const GetOptions(source: Source.cache));
        if (snap.docs.isNotEmpty) {
          final list = _toSortedList(snap);
          _setCache(cacheKey, list);
          _refreshFromServer(commercantId, cacheKey, list.length);
          return cut(list);
        }
      } catch (_) {}
    }

    try {
      QuerySnapshot<Map<String, dynamic>> snapshot;
      try {
        snapshot = await _db
            .collection('transactions')
            .where('commercantId', isEqualTo: commercantId)
            .get()
            .timeout(const Duration(seconds: 8));
      } catch (_) {
        snapshot = await _db
            .collection('transactions')
            .where('commercantId', isEqualTo: commercantId)
            .get(const GetOptions(source: Source.cache));
      }

      final list = _toSortedList(snapshot);
      _setCache(cacheKey, list);
      debugPrint('✅ [Service] ${list.length} transactions chargées pour $commercantId');
      return cut(list);
    } catch (e) {
      debugPrint('❌ [Service] Erreur getTransactionsByCommercant: $e');
      return cut(_cache[cacheKey] ?? []);
    }
  }

  List<TransactionModel> _toSortedList(QuerySnapshot<Map<String, dynamic>> snapshot) {
    final list = snapshot.docs.map((d) => TransactionModel.fromFirestore(d)).toList();
    list.sort((a, b) => b.dateCreation.compareTo(a.dateCreation));
    return list;
  }

  final Set<String> _refreshing = {};

  Future<void> _refreshFromServer(String commercantId, String cacheKey, int previousCount) async {
    if (!_refreshing.add(cacheKey)) return;
    try {
      final snap = await _db
          .collection('transactions')
          .where('commercantId', isEqualTo: commercantId)
          .get(const GetOptions(source: Source.server))
          .timeout(const Duration(seconds: 15));

      if (!_cache.containsKey(cacheKey)) return;

      final fresh = _toSortedList(snap);
      _setCache(cacheKey, fresh);
      if (fresh.length != previousCount) notifyListeners();
    } catch (_) {
      // Hors ligne ou lent : on garde ce qu'on a
    } finally {
      _refreshing.remove(cacheKey);
    }
  }

  // ─── GET QUICK STATS (Jour) ──────────────────────────────────────────────────
  Future<Map<String, dynamic>> getQuickStats(
    String commercantId, {
    bool forceRefresh = false,
  }) async {
    try {
      final now = DateTime.now();
      final startOfDay = DateTime(now.year, now.month, now.day, 0, 0, 0);
      final endOfDay = DateTime(now.year, now.month, now.day, 23, 59, 59);

      QuerySnapshot<Map<String, dynamic>> snapshot;
      try {
        snapshot = await _db
            .collection('transactions')
            .where('commercantId', isEqualTo: commercantId)
            .where('dateCreation', isGreaterThanOrEqualTo: Timestamp.fromDate(startOfDay))
            .where('dateCreation', isLessThanOrEqualTo: Timestamp.fromDate(endOfDay))
            .get(const GetOptions(source: Source.serverAndCache));
      } catch (_) {
        snapshot = await _db
            .collection('transactions')
            .where('commercantId', isEqualTo: commercantId)
            .where('dateCreation', isGreaterThanOrEqualTo: Timestamp.fromDate(startOfDay))
            .where('dateCreation', isLessThanOrEqualTo: Timestamp.fromDate(endOfDay))
            .get(const GetOptions(source: Source.cache));
      }

      double todayIncome = 0;
      double todayExpense = 0;

      for (final doc in snapshot.docs) {
        final t = TransactionModel.fromFirestore(doc);
        bool isRecette = (t.estRecette == true) || (t.type.toString().toLowerCase().contains('recette'));
        
        if (isRecette) {
          todayIncome += t.montant;
        } else {
          todayExpense += t.montant;
        }
      }

      return {
        'todayIncome': todayIncome,
        'todayExpense': todayExpense,
        'todayTransactionsCount': snapshot.docs.length,
      };
    } catch (e) {
      debugPrint('Erreur getQuickStats: $e');
      rethrow;
    }
  }

  // ─── GET PAR PÉRIODE ─────────────────────────────────────────────────────────
  Future<List<TransactionModel>> getTransactionsByPeriode(
    String commercantId,
    DateTime dateDebut,
    DateTime dateFin,
  ) async {
    try {
      final debut = DateTime(dateDebut.year, dateDebut.month, dateDebut.day, 0, 0, 0);
      final fin = DateTime(dateFin.year, dateFin.month, dateFin.day, 23, 59, 59);

      final snapshot = await _db
          .collection('transactions')
          .where('commercantId', isEqualTo: commercantId)
          .where('dateCreation', isGreaterThanOrEqualTo: Timestamp.fromDate(debut))
          .where('dateCreation', isLessThanOrEqualTo: Timestamp.fromDate(fin))
          .orderBy('dateCreation', descending: true)
          .get(const GetOptions(source: Source.serverAndCache));

      return snapshot.docs.map((doc) => TransactionModel.fromFirestore(doc)).toList();
    } catch (e) {
      debugPrint('Fallback local pour période: $e');
      final all = await getTransactionsByCommercant(commercantId);
      final debut = DateTime(dateDebut.year, dateDebut.month, dateDebut.day, 0, 0, 0);
      final fin = DateTime(dateFin.year, dateFin.month, dateFin.day, 23, 59, 59);

      return all.where((t) => !t.dateCreation.isBefore(debut) && !t.dateCreation.isAfter(fin)).toList()
        ..sort((a, b) => b.dateCreation.compareTo(a.dateCreation));
    }
  }

  // ─── GET DETAILED STATS ──────────────────────────────────────────────────────
  Future<Map<String, dynamic>> getDetailedStats(
    String commercantId,
    DateTime dateDebut,
    DateTime dateFin,
  ) async {
    try {
      final transactions = await getTransactionsByPeriode(commercantId, dateDebut, dateFin);

      double totalRecettes = 0;
      double totalDepenses = 0;
      int nombreRecettes = 0;
      int nombreDepenses = 0;
      final recettesParCategorie = <String, double>{};
      final depensesParCategorie = <String, double>{};

      for (final t in transactions) {
        bool isRecette = (t.estRecette == true) || (t.type.toString().toLowerCase().contains('recette'));
        if (isRecette) {
          totalRecettes += t.montant;
          nombreRecettes++;
          recettesParCategorie[t.categorie] = (recettesParCategorie[t.categorie] ?? 0) + t.montant;
        } else {
          totalDepenses += t.montant;
          nombreDepenses++;
          depensesParCategorie[t.categorie] = (depensesParCategorie[t.categorie] ?? 0) + t.montant;
        }
      }

      return {
        'totalRecettes': totalRecettes,
        'totalDepenses': totalDepenses,
        'beneficeNet': totalRecettes - totalDepenses,
        'nombreRecettes': nombreRecettes,
        'nombreDepenses': nombreDepenses,
        'nombreTransactions': transactions.length,
        'recettesParCategorie': recettesParCategorie,
        'depensesParCategorie': depensesParCategorie,
        'periode': {'debut': dateDebut, 'fin': dateFin},
      };
    } catch (e) {
      debugPrint('Erreur getDetailedStats: $e');
      rethrow;
    }
  }

  // ─── HELPERS ─────────────────────────────────────────────────────────────────
  Future<double> getTotalByPeriod(
    String commercantId,
    DateTime dateDebut,
    DateTime dateFin, {
    bool recettes = true,
  }) async {
    try {
      final stats = await getDetailedStats(commercantId, dateDebut, dateFin);
      return recettes ? stats['totalRecettes'] ?? 0 : stats['totalDepenses'] ?? 0;
    } catch (e) {
      return 0;
    }
  }

  Future<Map<String, double>> getTopCategories(
    String commercantId,
    DateTime dateDebut,
    DateTime dateFin, {
    bool recettes = true,
  }) async {
    try {
      final stats = await getDetailedStats(commercantId, dateDebut, dateFin);
      final categories = recettes
          ? stats['recettesParCategorie'] as Map<String, double>
          : stats['depensesParCategorie'] as Map<String, double>;

      final sorted = categories.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
      return {for (var e in sorted.take(5)) e.key: e.value};
    } catch (e) {
      return {};
    }
  }

  Future<List<TransactionModel>> getTransactionsByType(
    String commercantId,
    TypeTransaction type,
  ) async {
    try {
      final snapshot = await _db
          .collection('transactions')
          .where('commercantId', isEqualTo: commercantId)
          .where('type', isEqualTo: type.name)
          .orderBy('dateCreation', descending: true)
          .get(const GetOptions(source: Source.serverAndCache));

      return snapshot.docs.map((doc) => TransactionModel.fromFirestore(doc)).toList();
    } catch (e) {
      debugPrint('Erreur getTransactionsByType: $e');
      return [];
    }
  }

  Future<List<TransactionModel>> getTransactionsByCategorie(
    String commercantId,
    String categorie,
  ) async {
    try {
      final snapshot = await _db
          .collection('transactions')
          .where('commercantId', isEqualTo: commercantId)
          .where('categorie', isEqualTo: categorie)
          .orderBy('dateCreation', descending: true)
          .get(const GetOptions(source: Source.serverAndCache));

      return snapshot.docs.map((doc) => TransactionModel.fromFirestore(doc)).toList();
    } catch (e) {
      debugPrint('Erreur getTransactionsByCategorie: $e');
      return [];
    }
  }

  Future<List<TransactionModel>> searchTransactions(
    String commercantId,
    String searchTerm,
  ) async {
    try {
      final all = await getTransactionsByCommercant(commercantId);
      final term = searchTerm.toLowerCase();
      return all.where((t) {
        return t.description?.toLowerCase().contains(term) == true ||
            t.categorie.toLowerCase().contains(term);
      }).toList();
    } catch (e) {
      return [];
    }
  }

  // ─── UPDATE TRANSACTION (CORRIGÉ AVEC AWAIT) ─────────────────────────────────
  Future<void> updateTransaction(TransactionModel transaction) async {
    try {
      final oldDoc = await _db.collection('transactions').doc(transaction.id).get();
      if (!oldDoc.exists) throw Exception('Transaction introuvable');

      final old = TransactionModel.fromFirestore(oldDoc);
      final updatedTransaction = transaction.copyWith(dateModification: DateTime.now());
      final delta = updatedTransaction.impactSolde - old.impactSolde;

      await _db.collection('transactions').doc(updatedTransaction.id).set(
        updatedTransaction.toFirestore(), 
        SetOptions(merge: true)
      );

      invalidateCache(updatedTransaction.commercantId);
      notifyListeners();

      if (delta != 0) {
        await _db.runTransaction((firestoreTransaction) async {
          final userRef = _db.collection('utilisateurs').doc(updatedTransaction.commercantId);
          firestoreTransaction.update(userRef, {
            'soldeActuel': FieldValue.increment(delta),
          });
        });
      }
    } catch (e) {
      debugPrint('Erreur updateTransaction: $e');
      rethrow;
    }
  }

  // ─── DELETE TRANSACTION (CORRIGÉ AVEC AWAIT) ─────────────────────────────────
  Future<void> deleteTransaction(String transactionId, String commercantId) async {
    try {
      final doc = await _db.collection('transactions').doc(transactionId).get();
      if (!doc.exists) throw Exception('Transaction introuvable');

      final transaction = TransactionModel.fromFirestore(doc);

      await _db.collection('transactions').doc(transactionId).delete();

      invalidateCache(commercantId);
      notifyListeners();

      await _db.runTransaction((firestoreTransaction) async {
        final userRef = _db.collection('utilisateurs').doc(commercantId);
        firestoreTransaction.update(userRef, {
          'soldeActuel': FieldValue.increment(-transaction.impactSolde),
        });
      });
    } catch (e) {
      debugPrint('Erreur deleteTransaction: $e');
      rethrow;
    }
  }
}