"""APP + Producer: flight operations app -> Kafka.

Topics produced: flight-events, bookings, complaints
Topic consumed: control (storm / rush commands from the operations center)
"""
import json
import random
import threading
import time
import uuid
from datetime import datetime, timezone

from kafka import KafkaConsumer, KafkaProducer

AIRPORTS = ["ATL", "DFW", "DEN", "ORD", "LAX", "JFK", "LAS", "MCO", "MIA", "CLT", "SEA", "PHX", "SFO", "BOS"]
AIRLINES = ["AA", "DL", "UA", "WN", "B6", "AS"]
CABINS = {"ECONOMY": (90, 350), "PREMIUM": (300, 700), "BUSINESS": (700, 2000)}
TIERS = ["NONE", "NONE", "NONE", "SILVER", "SILVER", "GOLD", "PLATINUM"]
COMPLAINT_CATEGORIES = {"DELAY": "Flight delayed", "CANCELLATION": "Flight cancelled",
                        "BAGGAGE": "Baggage issue", "SERVICE": "Service on board"}

STORMS = {}        # airport -> storm end time
RUSH = {"extra": 0}

PASSENGERS = [{"passenger_id": f"P{n:05d}", "loyalty_tier": random.choice(TIERS)} for n in range(1, 5001)]



def connect():
    while True:
        try:
            return KafkaProducer(bootstrap_servers="kafka:9092",
                                 value_serializer=lambda v: json.dumps(v).encode(),
                                 key_serializer=lambda k: k.encode())
        except Exception:
            print("Waiting for Kafka ...")
            time.sleep(5)


def listen_for_commands():
    while True:
        try:
            consumer = KafkaConsumer("control", bootstrap_servers="kafka:9092",
                                     value_deserializer=lambda v: json.loads(v.decode()))
            for msg in consumer:
                cmd = msg.value
                if cmd.get("action") == "storm":
                    STORMS[cmd["airport"]] = time.time() + 600
                    print(f"Storm at {cmd['airport']} for 10 minutes", flush=True)
                elif cmd.get("action") == "rush":
                    RUSH["extra"] += 30
                    print("Rush: 30 extra flights", flush=True)
        except Exception:
            time.sleep(5)


def event(flight, event_type, status, delay=0):
    return {
        "event_id": str(uuid.uuid4()),
        "flight_id": flight["flight_id"],
        "event_type": event_type,
        "event_time": datetime.now(timezone.utc).isoformat(),
        "airline": flight["airline"],
        "origin": flight["origin"],
        "destination": flight["destination"],
        "status": status,
        "dep_delay_min": delay,
        "gate": flight.get("gate"),
    }


def new_flight():
    origin, destination = random.sample(AIRPORTS, 2)
    airline = random.choice(AIRLINES)
    number = random.randint(100, 2999)
    return {"flight_id": f"{airline}{number}-{uuid.uuid4().hex[:6]}",
            "airline": airline, "origin": origin, "destination": destination,
            "gate": f"{random.choice('ABCDE')}{random.randint(1, 40)}"}


def now():
    return datetime.now(timezone.utc).isoformat()


def bookings_for(flight):
    for passenger in random.sample(PASSENGERS, random.randint(3, 8)):
        cabin = random.choices(list(CABINS), weights=[80, 12, 8])[0]
        low, high = CABINS[cabin]
        yield {"booking_id": str(uuid.uuid4()), "flight_id": flight["flight_id"],
               "passenger_id": passenger["passenger_id"], "loyalty_tier": passenger["loyalty_tier"],
               "airline": flight["airline"], "origin": flight["origin"],
               "destination": flight["destination"], "cabin": cabin,
               "price_usd": round(random.uniform(low, high), 2), "booked_at": now()}


def complaint(flight, booking, category):
    return {"complaint_id": str(uuid.uuid4()), "flight_id": flight["flight_id"],
            "booking_id": booking["booking_id"], "passenger_id": booking["passenger_id"],
            "airline": flight["airline"], "category": category,
            "description": COMPLAINT_CATEGORIES[category], "created_at": now()}


def lifecycle(flight):
    yield "flight-events", event(flight, "SCHEDULED", "SCHEDULED")
    bookings = list(bookings_for(flight))
    for b in bookings:
        yield "bookings", b

    if random.random() < 0.03:
        yield "flight-events", event(flight, "CANCELLED", "CANCELLED")
        for b in bookings[:2]:
            yield "complaints", complaint(flight, b, "CANCELLATION")
        return

    delay = random.choice([0, 0, 0, 5, 10, 20, 35, 60])
    if STORMS.get(flight["origin"], 0) > time.time():
        delay = random.randint(60, 180)
    yield "flight-events", event(flight, "BOARDING", "BOARDING", delay)
    yield "flight-events", event(flight, "DEPARTED", "DEPARTED", delay)
    yield "flight-events", event(flight, "ARRIVED", "ARRIVED", delay)

    if delay >= 35:
        yield "complaints", complaint(flight, bookings[0], "DELAY")
    if random.random() < 0.05:
        yield "complaints", complaint(flight, random.choice(bookings), random.choice(["BAGGAGE", "SERVICE"]))


def main():
    producer = connect()
    threading.Thread(target=listen_for_commands, daemon=True).start()
    print("Producing flight events to Kafka ... (Ctrl+C to stop)")
    active = []
    sent = 0
    while True:
        if len(active) < 20 + RUSH["extra"]:
            active.append(lifecycle(new_flight()))

        flight_events = random.choice(active)
        try:
            topic, message = next(flight_events)
            producer.send(topic, key=message["flight_id"], value=message)
            sent += 1
            if sent % 50 == 0:
                print(f"{sent} events sent")
        except StopIteration:
            active.remove(flight_events)
            RUSH["extra"] = max(0, RUSH["extra"] - 1)

        time.sleep(0.2)


if __name__ == "__main__":
    main()
