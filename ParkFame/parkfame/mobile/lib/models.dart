const vehicleSizes = ['motorcycle', 'small']; // bike and car only

class SizeRate {
  final String label;
  final double ratePerBlock;
  SizeRate(this.label, this.ratePerBlock);
  factory SizeRate.fromJson(Map<String, dynamic> j) => SizeRate(j['label'] as String, (j['ratePerBlock'] as num).toDouble());
}

class RateConfig {
  final int blockHours;
  final int graceMinutes;
  final double overstayHours;
  final int longStayDays;
  final int longStayBlockHours;
  final Map<String, SizeRate> sizes;
  RateConfig(this.blockHours, this.graceMinutes, this.sizes, {this.overstayHours = 6, this.longStayDays = 30, this.longStayBlockHours = 24});
  factory RateConfig.fromJson(Map<String, dynamic> j) => RateConfig(
        (j['blockHours'] as num).toInt(),
        (j['graceMinutes'] as num).toInt(),
        (j['sizes'] as Map<String, dynamic>).map((k, v) => MapEntry(k, SizeRate.fromJson(v as Map<String, dynamic>))),
        overstayHours: ((j['overstayHours'] ?? 6) as num).toDouble(),
        longStayDays: ((j['longStayDays'] ?? j['bikeLongStayDays'] ?? 30) as num).toInt(),
        longStayBlockHours: ((j['longStayBlockHours'] ?? j['bikeLongStayBlockHours'] ?? 24) as num).toInt(),
      );
}

class Lot {
  final String id, name, address;
  final int capacity;
  final RateConfig rates;
  Lot(this.id, this.name, this.address, this.capacity, this.rates);
  factory Lot.fromJson(Map<String, dynamic> j) => Lot(
        j['id'] as String,
        j['name'] as String,
        (j['address'] ?? '') as String,
        (j['capacity'] as num).toInt(),
        RateConfig.fromJson(j['rates'] as Map<String, dynamic>),
      );
}

/// One cash payment received for a vehicle.
class Payment {
  final num amount;
  final DateTime at;
  Payment(this.amount, this.at);
  factory Payment.fromJson(Map<String, dynamic> j) => Payment(j['amount'] as num, DateTime.parse(j['at'] as String).toLocal());
}

class ParkSession {
  final String id, lotId, plate, size, status;
  final DateTime entryAt;
  final DateTime? exitAt;
  final num? amount;
  final int? minutes;
  final String? ownerName, ownerPhone, paymentMethod;
  final bool hasPhoto;
  final RateConfig? rates;
  final bool pending; // saved on this phone, not yet sent to the server
  final String parkingType; // 'standard' or 'day' (flat day-parking fee)
  final bool monthly; // a registered monthly car: billed UGX 2,000 per night
  final num paidAmount; // cash received so far (paid when checking in, or collected later)
  final List<Payment> payments;
  final DateTime? dayStart; // the 18-hour day this vehicle belongs to (starts when a vehicle is logged in)

  ParkSession({
    required this.id,
    required this.lotId,
    required this.plate,
    required this.size,
    required this.status,
    required this.entryAt,
    this.exitAt,
    this.amount,
    this.minutes,
    this.ownerName,
    this.ownerPhone,
    this.paymentMethod,
    this.hasPhoto = false,
    this.rates,
    this.pending = false,
    this.parkingType = 'standard',
    this.monthly = false,
    this.paidAmount = 0,
    this.payments = const [],
    this.dayStart,
  });

  bool get isDayParking => parkingType == 'day';

  /// The same record with one more payment (used while a payment is waiting to be sent).
  ParkSession withPayment(Payment p) => ParkSession(
        id: id,
        lotId: lotId,
        plate: plate,
        size: size,
        status: status,
        entryAt: entryAt,
        exitAt: exitAt,
        amount: amount,
        minutes: minutes,
        ownerName: ownerName,
        ownerPhone: ownerPhone,
        paymentMethod: paymentMethod,
        hasPhoto: hasPhoto,
        rates: rates,
        pending: pending,
        parkingType: parkingType,
        monthly: monthly,
        paidAmount: paidAmount + p.amount,
        payments: [...payments, p],
        dayStart: dayStart,
      );

  /// This record as a finished stay (used while a check-out is waiting to be sent).
  ParkSession asExited({required DateTime exitAt, required num amount, required int minutes}) => ParkSession(
        id: id,
        lotId: lotId,
        plate: plate,
        size: size,
        status: 'exited',
        entryAt: entryAt,
        exitAt: exitAt,
        amount: amount,
        minutes: minutes,
        ownerName: ownerName,
        ownerPhone: ownerPhone,
        paymentMethod: paymentMethod,
        hasPhoto: hasPhoto,
        rates: rates,
        pending: true,
        parkingType: parkingType,
        monthly: monthly,
        paidAmount: paidAmount,
        payments: payments,
        dayStart: dayStart,
      );

  String get sizeLabel => size == 'motorcycle' ? 'Bike' : 'Car';

  factory ParkSession.fromJson(Map<String, dynamic> j) => ParkSession(
        id: j['id'] as String,
        lotId: j['lotId'] as String,
        plate: j['plate'] as String,
        size: j['size'] as String,
        status: j['status'] as String,
        entryAt: DateTime.parse(j['entryAt'] as String).toLocal(),
        exitAt: j['exitAt'] == null ? null : DateTime.parse(j['exitAt'] as String).toLocal(),
        amount: j['amount'] as num?,
        minutes: (j['minutes'] as num?)?.toInt(),
        ownerName: j['ownerName'] as String?,
        ownerPhone: j['ownerPhone'] as String?,
        paymentMethod: j['paymentMethod'] as String?,
        hasPhoto: (j['hasPhoto'] ?? false) as bool,
        rates: j['rates'] == null ? null : RateConfig.fromJson(j['rates'] as Map<String, dynamic>),
        parkingType: (j['parkingType'] ?? 'standard') as String,
        monthly: (j['monthly'] ?? false) as bool,
        paidAmount: (j['paidAmount'] ?? 0) as num,
        payments: ((j['payments'] ?? <dynamic>[]) as List<dynamic>).map((e) => Payment.fromJson(Map<String, dynamic>.from(e as Map))).toList(),
        dayStart: j['dayStart'] == null ? null : DateTime.parse(j['dayStart'] as String).toLocal(),
      );
}

class Quote {
  final int minutes, blocks;
  final num ratePerBlock, amount;
  final DateTime? nextIncreaseAt; // null for day parking (flat fee)
  final num paidAmount, balance; // balance = what is still owed
  Quote(this.minutes, this.blocks, this.ratePerBlock, this.amount, this.nextIncreaseAt, {this.paidAmount = 0, this.balance = 0});
  factory Quote.fromJson(Map<String, dynamic> j) => Quote(
        (j['minutes'] as num).toInt(),
        (j['blocks'] as num).toInt(),
        j['ratePerBlock'] as num,
        j['amount'] as num,
        j['nextIncreaseAt'] == null ? null : DateTime.parse(j['nextIncreaseAt'] as String).toLocal(),
        paidAmount: (j['paidAmount'] ?? 0) as num,
        balance: (j['balance'] ?? 0) as num,
      );
}
