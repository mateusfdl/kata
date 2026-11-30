import { UserRepository } from "./user-repository";
class OrderService {
  constructor(private repo: UserRepository) {}
  create() {
    this.repo.find(1);
  }
}
